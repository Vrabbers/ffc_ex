defmodule FfcEx.GameCmdParser do
  def parse(string) do
    if String.starts_with?(string, "!") do
        case string |> String.slice(1..-1//1) |> String.trim() |> Integer.parse() do
          {int, rest} -> parse_rest(int, String.trim(rest))
          :error -> parse_rest(nil, string)
        end
    else
      parse_rest(nil, string)
    end
  end

  defp parse_rest(game_id, rest) do
    split =
      rest
      |> String.trim()
      |> String.split(~r/\s+/, parts: 2)
      |> List.update_at(0, &String.downcase/1)
      |> Enum.map(&String.trim/1)

    result =
      case split do
        ["hand"] -> :hand
        ["status"] -> :status
        ["draw"] -> :draw
        ["pass"] -> :pass
        ["nudge"] -> :nudge
        ["help"] -> :help
        ["ffc"] -> :ffc
        ["!"] -> :challenge
        ["drop"] -> :drop
        ["spectate"] -> :spectate
        ["chat", arg] -> {:chat, arg}
        ["play", card] -> {:play, card}
        _ -> {:chat, rest}
      end

    {game_id, result}
  end
end
