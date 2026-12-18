defmodule FfcEx.Discord do
  use GenServer

  @time_to_live :timer.minutes(15)
  @sweep_interval :timer.minutes(5)
  
  @table __MODULE__
  
  # -- Client --
  
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end
  
  def uname(uid) when is_integer(uid) do
    {:ok, user} = get_user(uid)
    uname(user)
  end

  def uname(user) do
    case user.discriminator do
      "0" -> user.username
      x -> "#{user.username}\##{x}"
    end
  end

  def get_user(uid) do
    case get_cache({:user, uid}) do
      {:ok, user} -> 
        {:ok, user}

      _ -> 
        {:ok, user} = Nostrum.Api.User.get(uid)
        put_cache({:user, uid}, user)
        {:ok, user}
    end
  end

  defp get_cache(key) do
    case :ets.lookup(@table, key) do
      [{^key, {value, _expiry}}] -> {:ok, value}
      _ -> nil
    end
  end

  defp put_cache(key, value) do
    GenServer.call(__MODULE__, {:put, key, value})
  end

  defp delete_cache(key) do
    GenServer.call(__MODULE__, {:delete, key})
  end
  
  # -- Server --
  
  @impl true
  def init([]) do
    :ets.new(@table, [:set, :protected, :named_table, read_concurrency: true])
    schedule_sweep()
    {:ok, {}}
  end

  @impl true
  def handle_call({:put, key, value}, _from, state) do
    expiry = System.monotonic_time(:millisecond) + @time_to_live
    :ets.insert(@table, {key, {value, expiry}})
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:delete, key}, _from, state) do
    :ets.delete(@table, key)
    {:reply, :ok, state}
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
  
  defp schedule_sweep() do
    Process.send_after(self(), :sweep, @sweep_interval)
  end
end
