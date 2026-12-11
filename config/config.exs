import Config

config :logger,
  level: if(Mix.env() == :prod, do: :info, else: :debug)

config :ffc_ex,
  color: if(Mix.env() == :prod, do: 0xFF3F3F, else: 0x4251F5)

config :nostrum,
  gateway_intents: [
    :guild_messages,
    :direct_messages,
    :message_content
  ],
  ffmpeg: false
