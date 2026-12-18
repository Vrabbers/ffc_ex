defmodule FfcEx.Discord.DmWorker do
  use GenServer, restart: :temporary

  alias Nostrum.Api

  require Logger

  @registry FfcEx.Discord.DmRegistry
  @supervisor FfcEx.Discord.DmSupervisor
  @idle_timeout :timer.minutes(15)
  @max_queue_size 50
  @max_retries 3
  @retry_base_ms 500
  @cannot_dm_code 50_007

  defstruct [
    :user_id,
    :dm_channel_id,
    :idle_timer_ref,
    :retry_timer_ref,
    queue: :queue.new(),
    queue_len: 0,
    draining?: false
  ]

  ## Client API

  @spec start_link(integer()) :: GenServer.on_start()
  def start_link(user_id) do
    GenServer.start_link(__MODULE__, user_id, name: {:via, Registry, {@registry, user_id}})
  end

  @spec ensure_started(integer()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(user_id) do
    case Registry.lookup(@registry, user_id) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(@supervisor, {__MODULE__, user_id}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, _} = err -> err
        end
    end
  end

  @spec enqueue_send(integer(), term(), term()) :: :ok | {:error, term()}
  def enqueue_send(user_id, game_id, payload) do
    with {:ok, pid} <- ensure_started(user_id) do
      GenServer.cast(pid, {:enqueue, {:send, game_id, payload}})
    end
  end

  @spec enqueue_react(integer(), integer(), integer(), term()) :: :ok | {:error, term()}
  def enqueue_react(user_id, channel_id, msg_id, emoji) do
    with {:ok, pid} <- ensure_started(user_id) do
      GenServer.cast(pid, {:enqueue, {:react, channel_id, msg_id, emoji}})
    end
  end

  @spec send_sync(integer(), term(), timeout()) :: :ok | {:error, term()}
  def send_sync(user_id, payload, timeout \\ 10_000) do
    with {:ok, pid} <- ensure_started(user_id) do
      GenServer.call(pid, {:send_sync, payload}, timeout)
    end
  end

  ## Server Callbacks

  @impl true
  def init(user_id) do
    state = %__MODULE__{
      user_id: user_id,
      idle_timer_ref: schedule_idle()
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:enqueue, item}, state) do
    if state.queue_len >= @max_queue_size do
      Logger.warning(
        "DmWorker queue full for user #{state.user_id}; dropping #{inspect(elem(item, 0))}"
      )

      {:noreply, state}
    else
      {:noreply, push_item(state, item)}
    end
  end

  @impl true
  def handle_call({:send_sync, payload}, from, state) do
    if state.queue_len >= @max_queue_size do
      {:reply, {:error, :queue_full}, state}
    else
      {:noreply, push_item(state, {:send_sync, from, payload})}
    end
  end

  @impl true
  def handle_info(:drain, state) do
    state = %{state | retry_timer_ref: nil}

    case :queue.out(state.queue) do
      {:empty, _} ->
        {:noreply, %{state | draining?: false, queue_len: 0, idle_timer_ref: schedule_idle()}}

      {{:value, {item, attempt}}, rest} ->
        {result, state} = execute_item(item, state)
        handle_outcome(result, item, attempt, rest, state)
    end
  end

  @impl true
  def handle_info(:idle_timeout, state) do
    if state.queue_len == 0 and not state.draining? do
      {:stop, :normal, state}
    else
      {:noreply, %{state | idle_timer_ref: nil}}
    end
  end

  ## Helpers

  defp push_item(state, item) do
    cancel_timer(state.idle_timer_ref)
    queue = :queue.in({item, 0}, state.queue)
    state = %{state | queue: queue, queue_len: state.queue_len + 1, idle_timer_ref: nil}

    if state.draining? do
      state
    else
      send(self(), :drain)
      %{state | draining?: true}
    end
  end

  defp execute_item({:send, _game_id, payload}, state) do
    send_dm(payload, state)
  end

  defp execute_item({:send_sync, _from, payload}, state) do
    send_dm(payload, state)
  end

  defp execute_item({:react, channel_id, msg_id, emoji}, state) do
    {Api.Message.react(channel_id, msg_id, emoji), state}
  end

  defp send_dm(payload, %{dm_channel_id: nil} = state) do
    case Api.User.create_dm(state.user_id) do
      {:ok, %{id: channel_id}} ->
        state = %{state | dm_channel_id: channel_id}
        {Api.Message.create(channel_id, payload), state}

      {:error, _} = err ->
        {err, state}
    end
  end

  defp send_dm(payload, state) do
    {Api.Message.create(state.dm_channel_id, payload), state}
  end

  defp handle_outcome(result, item, _attempt, rest, state)
       when result == :ok or (is_tuple(result) and elem(result, 0) == :ok) do
    maybe_reply(item, :ok)
    advance_queue(rest, state)
  end

  defp handle_outcome({:error, reason}, item, attempt, rest, state) do
    case classify_error(reason) do
      :cannot_dm ->
        Logger.warning("Cannot DM user #{state.user_id}: #{inspect(reason)}")
        handle_cannot_dm(item, rest, state)

      :transient when attempt < @max_retries ->
        requeued = :queue.in_r({item, attempt + 1}, rest)
        delay = @retry_base_ms * Integer.pow(2, attempt)
        retry_ref = Process.send_after(self(), :drain, delay)

        {:noreply,
         %{
           state
           | queue: requeued,
             queue_len: :queue.len(requeued),
             retry_timer_ref: retry_ref,
             draining?: true
         }}

      _permanent_or_exhausted ->
        Logger.warning(
          "Dropping Discord action for user #{state.user_id} after error: #{inspect(reason)}"
        )

        state = maybe_invalidate_channel(reason, item, state)
        maybe_reply(item, {:error, reason})
        advance_queue(rest, state)
    end
  end

  defp handle_cannot_dm({:send_sync, from, _payload}, rest, state) do
    GenServer.reply(from, {:error, :cannot_dm})
    advance_queue(rest, state)
  end

  defp handle_cannot_dm({:send, game_id, _payload}, rest, state) do
    filtered_rest = drop_game_messages(rest, game_id)
    notify_unreachable(game_id, state.user_id)
    advance_queue(filtered_rest, state)
  end

  defp handle_cannot_dm({:react, _, _, _}, rest, state) do
    advance_queue(rest, state)
  end

  defp drop_game_messages(queue, game_id) do
    queue
    |> :queue.to_list()
    |> Enum.reject(fn
      {{:send, ^game_id, _}, _attempt} -> true
      _ -> false
    end)
    |> :queue.from_list()
  end

  defp advance_queue(next_queue, state) do
    if :queue.is_empty(next_queue) do
      {:noreply, %{state | queue: next_queue, queue_len: 0, draining?: false, idle_timer_ref: schedule_idle()}}
    else
      send(self(), :drain)
      {:noreply, %{state | queue: next_queue, queue_len: :queue.len(next_queue), draining?: true}}
    end
  end

  defp maybe_invalidate_channel(%Nostrum.Error.ApiError{status_code: 404}, item, state)
       when elem(item, 0) in [:send, :send_sync] do
    %{state | dm_channel_id: nil}
  end

  defp maybe_invalidate_channel(_reason, _item, state), do: state

  defp maybe_reply({:send_sync, from, _payload}, reply), do: GenServer.reply(from, reply)
  defp maybe_reply(_item, _reply), do: :ok

  defp classify_error(%Nostrum.Error.ApiError{response: %{code: @cannot_dm_code}}), do: :cannot_dm
  defp classify_error(%Nostrum.Error.ApiError{response: %{"code" => @cannot_dm_code}}), do: :cannot_dm

  defp classify_error(%Nostrum.Error.ApiError{status_code: code})
       when code == 429 or (is_integer(code) and code >= 500),
       do: :transient

  defp classify_error(%Nostrum.Error.ApiError{status_code: nil}), do: :transient
  defp classify_error(%Nostrum.Error.ApiError{}), do: :permanent
  defp classify_error(_other), do: :transient

  defp schedule_idle do
    Process.send_after(self(), :idle_timeout, @idle_timeout)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp notify_unreachable(nil, _uid), do: :ok

  defp notify_unreachable(game_id, uid) do
    case Registry.lookup(FfcEx.GameRegistry, game_id) do
      [{pid, _}] -> GenServer.cast(pid, {:dm_unreachable, uid})
      [] -> :ok
    end
  end
end
