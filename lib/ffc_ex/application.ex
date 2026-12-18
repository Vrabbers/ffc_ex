defmodule FfcEx.Application do
  use Application

  @impl true
  def start(_type, _args) do
    bot_options = %{
      name: FfcEx.Bot,
      consumer: FfcEx.BaseConsumer,
      intents: [
        :guild_messages,
        :direct_messages,
        :message_content
      ],
      wrapped_token: fn -> Application.fetch_env!(:ffc_ex, :bot_token) end
    }

    children = [
      {Task.Supervisor, name: FfcEx.TaskSupervisor},
      {Registry, keys: :unique, name: FfcEx.Discord.DmRegistry},
      {DynamicSupervisor, name: FfcEx.Discord.DmSupervisor, strategy: :one_for_one},
      FfcEx.Discord,
      FfcEx.PlayerRouter,
      FfcEx.GameRegistrySupervisor,
      FfcEx.GameLobbies,
      FfcEx.RateLimit,
      {Nostrum.Bot, bot_options}
    ]

    opts = [strategy: :one_for_one, name: FfcEx.Supervisor]
    Supervisor.start_link(children, opts)
  end
end

defmodule FfcEx.GameRegistrySupervisor do
  use Supervisor

  def start_link([]) do
    Supervisor.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init([]) do
    children = [
      {DynamicSupervisor, name: FfcEx.GameSupervisor},
      {Registry, keys: :unique, name: FfcEx.GameRegistry}
    ]

    # The registry and the supervisor are interdependent
    Supervisor.init(children, strategy: :one_for_all)
  end
end

defmodule FfcEx.RateLimit do
  use Hammer, backend: :atomic, algorithm: :fix_window
end
