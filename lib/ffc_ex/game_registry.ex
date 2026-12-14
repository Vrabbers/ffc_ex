defmodule FfcEx.GameRegistry do
  alias FfcEx.GameSupervisor
  alias FfcEx.GameResponder
  alias FfcEx.Lobby

  @spec create_game(Lobby.t()) :: pid()
  def create_game(lobby) do
    {:ok, pid} = DynamicSupervisor.start_child(GameSupervisor, {GameResponder, lobby})
    pid
  end

  @spec get_game_responder(Lobby.id()) :: pid() | nil
  def get_game_responder(id) do
    case Registry.lookup(__MODULE__, id) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end
end
