import Config

config :ffc_ex,
  debug_guild: System.get_env("DEBUG_GUILD"),
  bot_token: (System.get_env("BOT_TOKEN") || File.read!("token.txt")) |> String.trim()
