defmodule FfcEx.BaseConsumer do
  @behaviour Nostrum.Consumer

  alias FfcEx.GameResponder
  alias FfcEx.Interactions
  alias FfcEx.{GameCmdParser, GameRegistry, PlayerRouter}
  alias Nostrum.{Struct.Event, Struct.User, Struct.Message}

  require Logger

  @impl true
  def handle_event({:READY, %Event.Ready{v: v}, _ws_state}) do
    Logger.info("#{__MODULE__} ready on gateway v#{v}.")
    Interactions.prepare_app_commands()
  end

  @impl true
  def handle_event({:INTERACTION_CREATE, interaction, _ws_state}) do
    :ok = Interactions.handle(interaction)
  end

  @impl true
  def handle_event({:MESSAGE_CREATE, %Message{author: %User{bot: nil}, guild_id: nil} = msg, _}) do
    # Handle DM message
    {int, cmd} = GameCmdParser.parse(msg.content)

    game =
      case int do
        nil ->
          id = PlayerRouter.lookup(msg.author.id)
          GameRegistry.get_game_responder(id)

        x ->
          GameRegistry.get_game_responder(x)
      end

    if game != nil and GameResponder.part_of?(game, msg.author.id) do
      if int != nil do
        PlayerRouter.set_for(msg.author.id, int)
      end

      GameResponder.command(game, msg, cmd)
    end
  end

  @impl true
  def handle_event(_event), do: :ok
end
