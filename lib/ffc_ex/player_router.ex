defmodule FfcEx.PlayerRouter do
  use GenServer

  def start_link([]) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  def lookup(user) do
    case :ets.lookup(__MODULE__, user) do
      [{^user, id}] -> id
      [] -> nil
    end
  end

  def add_all_to(users, id) do
    GenServer.call(__MODULE__, {:add_all_to, users, id})
  end

  def set_for(user, id) do
    GenServer.call(__MODULE__, {:set_for, user, id})
  end

  @impl true
  def init([]) do
    table = :ets.new(__MODULE__, [:named_table, read_concurrency: true])
    {:ok, table}
  end

  @impl true
  def handle_call({:add_all_to, users, id}, _from, table) do
    entries = Enum.map(users, &{&1, id})
    :ets.insert(table, entries)
    {:reply, :ok, table}
  end

  @impl true
  def handle_call({:set_for, user, id}, _from, table) do
    :ets.insert(table, {user, id})
    {:reply, :ok, table}
  end
end
