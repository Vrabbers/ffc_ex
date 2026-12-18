defmodule FfcEx.Discord do
  use GenServer

  alias FfcEx.Discord.DmWorker
  alias Nostrum.Api

  require Logger

  @time_to_live :timer.minutes(15)
  @sweep_interval :timer.minutes(5)

  @table __MODULE__

  # -- Client --

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec uname(integer() | map()) :: String.t()
  def uname(uid) when is_integer(uid) do
    case get_user(uid) do
      {:ok, user} -> uname(user)
      {:error, _reason} -> "<@#{uid}>"
    end
  end

  def uname(user) do
    case Map.get(user, :discriminator) do
      "0" -> user.username
      nil -> user.username
      x -> "#{user.username}\##{x}"
    end
  end

  @spec cache_user(map()) :: :ok
  def cache_user(%{id: uid} = user) when is_integer(uid) do
    put_cache({:user, uid}, user)
  end

  def cache_user(_user), do: :ok

  @spec get_user(integer()) :: {:ok, map()} | {:error, term()}
  def get_user(uid) when is_integer(uid) do
    case get_cache({:user, uid}) do
      {:ok, user} ->
        {:ok, user}

      :miss ->
        case Api.User.get(uid) do
          {:ok, user} ->
            put_cache({:user, uid}, user)
            {:ok, user}

          {:error, reason} = err ->
            Logger.warning("Failed to fetch Discord user #{uid}: #{inspect(reason)}")
            err
        end
    end
  end

  @spec dm(integer(), term(), term()) :: :ok | {:error, term()}
  def dm(user_id, game_id, payload) do
    DmWorker.enqueue_send(user_id, game_id, payload)
  end

  @spec broadcast([integer()], term(), term()) :: :ok
  def broadcast(user_ids, game_id, payload) do
    Enum.each(user_ids, &dm(&1, game_id, payload))
  end

  @spec react(integer(), integer(), integer(), term()) :: :ok | {:error, term()}
  def react(user_id, channel_id, msg_id, emoji) do
    DmWorker.enqueue_react(user_id, channel_id, msg_id, emoji)
  end

  @spec probe_dm(integer(), term(), timeout()) :: :ok | {:error, term()}
  def probe_dm(user_id, payload, timeout \\ 10_000) do
    DmWorker.send_sync(user_id, payload, timeout)
  end

  # -- Server --

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)

    match_spec = [
      {{:_, {:_, :"$1"}}, [{:"=<", :"$1", now}], [true]}
    ]

    :ets.select_delete(@table, match_spec)
    schedule_sweep()
    {:noreply, state}
  end

  # -- Helpers --

  defp get_cache(key) do
    if :ets.whereis(@table) != :undefined do
      now = System.monotonic_time(:millisecond)

      case :ets.lookup(@table, key) do
        [{^key, {value, expiry}}] when expiry > now -> {:ok, value}
        _ -> :miss
      end
    else
      :miss
    end
  end

  defp put_cache(key, value) do
    if :ets.whereis(@table) != :undefined do
      expiry = System.monotonic_time(:millisecond) + @time_to_live
      :ets.insert(@table, {key, {value, expiry}})
    end

    :ok
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval)
  end
end
