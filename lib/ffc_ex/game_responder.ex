defmodule FfcEx.GameResponder do
  alias FfcEx.Discord
  alias Nostrum.Struct.Embed.Field
  alias Nostrum.Struct.User
  alias Nostrum.Cache.Me
  alias Nostrum.Struct.Embed.Thumbnail
  alias FfcEx.PlayerRouter
  alias Nostrum.Struct.Embed
  alias FfcEx.Game
  alias FfcEx.Game.Card

  use GenServer, restart: :temporary

  require Logger

  @idle_timeout :timer.minutes(10)
  @idle_warning_lead :timer.minutes(2)

  def start_game(pid) do
    GenServer.call(pid, :start_game, :infinity)
  end

  def command(pid, msg, command) do
    uid = msg.author.id
    msg_meta = {msg.channel_id, msg.id}

    case FfcEx.RateLimit.hit("game_cmd:#{uid}", :timer.seconds(6), 2) do
      {:allow, _} ->
        GenServer.cast(pid, {:cmd, uid, msg_meta, command})

      {:deny, _} ->
        Discord.react(uid, msg.channel_id, msg.id, URI.encode("⏰"))
    end
  end

  def part_of?(pid, uid) do
    GenServer.call(pid, {:part_of?, uid})
  end

  def start_link(lobby) do
    GenServer.start_link(__MODULE__, lobby,
      name: {:via, Registry, {FfcEx.GameRegistry, lobby.id}}
    )
  end

  @impl true
  def init(lobby) do
    game = Game.init(lobby)
    Process.flag(:trap_exit, true)
    {:ok, %{spectators: lobby.spectators, game: game, id: lobby.id, idle_timer: nil}}
  end

  @impl true
  def terminate(reason, responder) do
    # Although :shutdown and {:shutdown, _} are also 'normal' reasons, they indicate that this
    # decision to end the process did not arrive from myself, so we still inform the participants
    if reason not in [:normal, :cannot_dm] do
      Discord.broadcast(
        participants(responder),
        responder.id,
        """
        🔴 Unfortunately, game \##{responder.id} has closed due to an error. \
        Use `/create` to start a new game.
        """
      )
    end
  end

  @impl true
  def handle_call(:start_game, _from, responder) do
    responses =
      for user <- participants(responder) do
        {Discord.probe_dm(user, "Starting game \##{responder.id}..."), user}
      end

    if Enum.all?(responses, fn {resp, _} -> resp == :ok end) do
      {resp, game} = Game.start_game(responder.game)
      responder = %{responder | game: game}
      dispatch(respond(resp, responder), responder.id, :no_author)
      PlayerRouter.add_all_to(participants(responder), responder.id)
      {:reply, :ok, reset_idle_timer(responder)}
    else
      {:stop, :cannot_dm, {:cannot_dm, for({{:error, _}, user} <- responses, do: user)},
       responder}
    end
  end

  @impl true
  def handle_call({:part_of?, uid}, _from, responder) do
    {:reply, uid in participants(responder), responder}
  end

  @impl true
  def handle_cast({:cmd, uid, msg_meta, cmd}, responder) do
    handle_command(cmd, uid, msg_meta, reset_idle_timer(responder))
  end

  @impl true
  def handle_cast({:dm_unreachable, uid}, responder) do
    Logger.warning("User #{uid} is unreachable via DM in game \##{responder.id}")
    {:noreply, responder}
  end

  @impl true
  def handle_info({:idle_warning, token}, %{idle_timer: {_, token}} = responder) do
    timeout = DateTime.add(DateTime.utc_now(), @idle_warning_lead, :millisecond)

    dispatch(
      broadcast(
        responder,
        """
        ⚠️ Game \##{responder.id} will end due to inactivity <t:#{DateTime.to_unix(timeout)}:R>. \
        Send a command to keep the game alive.
        """
      ),
      responder.id,
      :no_author
    )

    timer = Process.send_after(self(), {:idle_timeout, token}, @idle_warning_lead)
    {:noreply, %{responder | idle_timer: {timer, token}}}
  end

  def handle_info({:idle_timeout, token}, %{idle_timer: {_, token}} = responder) do
    dispatch(
      broadcast(
        responder,
        """
        ⏰ Game \##{responder.id} has ended due to 10 minutes of inactivity. \
        Use `/create` to start a new game.
        """
      ),
      responder.id,
      :no_author
    )

    {:stop, :normal, responder}
  end

  def handle_info({event, _stale_token}, responder)
      when event in [:idle_warning, :idle_timeout] do
    {:noreply, responder}
  end

  defp handle_command({:chat, message}, uid, {channel_id, msg_id}, responder) do
    if String.length(message) > 200 or String.count(message, "\n") > 3 do
      Discord.react(uid, channel_id, msg_id, URI.encode("❗"))
      {:noreply, responder}
    else
      str =
        if(uid in responder.game.players) do
          "*\##{responder.id}* **#{Discord.uname(uid)}:** #{message}"
        else
          "*\##{responder.id} Spectator #{Discord.uname(uid)}:* #{message}"
        end

      dispatch(broadcast_except(responder, [uid], str), responder.id, uid)
      Discord.react(uid, channel_id, msg_id, URI.encode("✅"))
      {:noreply, responder}
    end
  end

  defp handle_command(:status, uid, _msg_meta, responder) do
    {[current | others], card} = Game.status(responder.game)

    field_text =
      "**#{format_player_cards(current)}\n**" <>
        (others |> Enum.map_join("\n", &format_player_cards/1))

    embed =
      %Embed{
        title: "Game status",
        fields: [
          %Field{name: "Current card", value: Card.to_string(card)},
          %Field{name: "Players", value: field_text <> "\n*Play continues downwards*"}
        ],
        color: Application.fetch_env!(:ffc_ex, :color)
      }
      |> footer_color(responder)

    dispatch(tell(uid, embeds: [embed]), responder.id, uid)
    {:noreply, responder}
  end

  defp handle_command(:hand, uid, _msg_meta, responder) do
    if uid in responder.game.players do
      current_card = responder.game.current_card
      hand = responder.game.hands[uid]

      embed =
        %Embed{
          title: "Your hand",
          description: formatted_hand(hand, current_card)
        }
        |> footer_color(responder)

      dispatch(tell(uid, embeds: [embed]), responder.id, uid)
      {:noreply, responder}
    else
      dispatch(tell(uid, "You don't have a hand!"), responder.id, uid)
      {:noreply, responder}
    end
  end

  defp handle_command({:play, card_str}, uid, _msg_meta, responder) do
    if uid in responder.game.players do
      case Card.parse(card_str) do
        :error ->
          dispatch(tell(uid, "Invalid card."), responder.id, uid)
          {:noreply, responder}

        {:ok, {wild, nil}} ->
          tell(
            uid,
            "Please specify a wildcard color! For example, if you want to change the color of" <>
              " play to blue, type `play #{Card.to_string({wild, :blue})}`."
          )
          |> dispatch(responder.id, uid)

          {:noreply, responder}

        {:ok, card} ->
          do_play_card(responder, uid, card)
      end
    else
      dispatch(tell(uid, "You are not playing in this game."), responder.id, uid)
      {:noreply, responder}
    end
  end

  defp handle_command(:nudge, uid, {channel_id, msg_id}, responder) do
    [current_player | _] = responder.game.players

    if current_player == uid do
      dispatch(tell(uid, "It's your turn right now!\n-\# Go nudge yourself!"), responder.id, uid)
      {:noreply, responder}
    else
      response =
        tell(
          current_player,
          """
          **#{Discord.uname(uid)}** wished to remind you it's your turn to play by giving you a gentle \
          nudge. *Nudge!*
          """
        )

      dispatch(response, responder.id, uid)
      Discord.react(uid, channel_id, msg_id, URI.encode("✅"))
      {:noreply, responder}
    end
  end

  defp handle_command(:help, uid, _msg_meta, responder) do
    embed =
      %Embed{
        title: "Help",
        description:
          "[Click here to view game instructions!](https://vrabbers.github.io/ffc_ex/index.html)"
      }
      |> footer_color(responder)

    dispatch(tell(uid, embeds: [embed]), responder.id, uid)
    {:noreply, responder}
  end

  defp handle_command(:drop, uid, _msg_meta, responder) do
    if uid in responder.game.players do
      do_drop_player(responder, uid)
    else
      dispatch(tell(uid, "You have stopped spectating the game."), responder.id, uid)
      {:noreply, %{responder | spectators: responder.spectators -- [uid]}}
    end
  end

  defp handle_command(:spectate, uid, _msg_meta, responder) do
    if uid in responder.game.players do
      responder = %{responder | spectators: [uid | responder.spectators]}
      do_drop_player(responder, uid)
    else
      dispatch(tell(uid, "You are already spectating the game."), responder.id, uid)
      {:noreply, responder}
    end
  end

  for {cmd, fun} <- [
        {:draw, &Game.draw/2},
        {:pass, &Game.pass/2},
        {:challenge, &Game.challenge/2},
        {:ffc, &Game.call_ffc/2}
      ] do
    defp handle_command(unquote(cmd), uid, _msg_meta, responder) do
      do_player_command(responder, uid, unquote(fun))
    end
  end

  defp reset_idle_timer(responder) do
    if responder.idle_timer do
      {timer, _token} = responder.idle_timer
      Process.cancel_timer(timer)
    end

    token = make_ref()
    timer = Process.send_after(self(), {:idle_warning, token}, @idle_timeout - @idle_warning_lead)
    %{responder | idle_timer: {timer, token}}
  end

  defp do_player_command(responder, uid, fun) do
    if uid in responder.game.players do
      {resp, game} = fun.(responder.game, uid)
      responder = %{responder | game: game}
      dispatch(respond(resp, responder), responder.id, uid)
      {:noreply, responder}
    else
      dispatch(tell(uid, "You are not playing in this game."), responder.id, uid)
      {:noreply, responder}
    end
  end

  defp do_play_card(responder, uid, card) do
    {resp, game} = Game.play(responder.game, uid, card)
    responder = %{responder | game: game}
    dispatch(respond(resp, responder), responder.id, uid)

    if is_list(resp) and Enum.any?(resp, fn r -> match?({:end, _}, r) end) do
      # Victory!
      {:stop, :normal, responder}
    else
      {:noreply, responder}
    end
  end

  defp do_drop_player(responder, uid) do
    {resp, game} = Game.drop_player(responder.game, uid)
    responder = %{responder | game: game}
    dispatch(respond(resp, responder), responder.id, uid)

    if Enum.any?(resp, fn r -> match?({:end, _}, r) end) do
      # Stop game, not enough players.
      {:stop, :normal, responder}
    else
      {:noreply, responder}
    end
  end

  defp dispatch(messages, game_id, author_id) when is_list(messages) do
    Enum.each(messages, &dispatch(&1, game_id, author_id))
  end

  defp dispatch({:tell, :author, msg}, game_id, author_id) do
    Discord.dm(author_id, game_id, msg)
  end

  defp dispatch({:tell, uid, msg}, game_id, _author_id) do
    Discord.dm(uid, game_id, msg)
  end

  defp dispatch({:broadcast_to, uids, msg}, game_id, _author_id) do
    Discord.broadcast(uids, game_id, msg)
  end

  defp respond(terms, responder) when is_list(terms) do
    terms |> Enum.reverse() |> Enum.map(&respond(&1, responder))
  end

  defp respond(:welcome, responder) do
    self = Me.get()

    embed =
      %Embed{
        title: "Final Fantastic Card",
        description: """
        Welcome to Final Fantastic Card!

        [Click here to view game instructions!](https://vrabbers.github.io/ffc_ex/index.html)
        """,
        thumbnail: %Thumbnail{url: User.avatar_url(self, "png")}
      }
      |> footer_color(responder)

    broadcast(responder, embeds: [embed])
  end

  defp respond({:normal_turn, uid, hand, card, conditions}, responder) do
    embed =
      %Embed{
        title: "Your turn!",
        fields: [
          %Field{name: "Current card", value: Card.to_string(card)}
        ]
      }
      |> footer_color(responder)
      |> put_cond_fields(conditions, hand, card, responder)

    [
      tell(uid, embeds: [embed]),
      global_turn_msg(responder, uid)
    ]
  end

  defp respond({{:wild4_challenge_turn, challenged}, uid, _hand, _card, _cond}, responder) do
    embed =
      %Embed{
        title: "Wild Draw 4 challenge",
        description: """
        **#{Discord.uname(challenged)}** has played a Wild Draw 4. If you think it was played \
        illegally, use `!` to challenge their decision. Use `draw` to accept and draw 4 cards.
        *If you lose the challenge, you draw 6 cards. If you win, they draw 4 cards.*
        """
      }
      |> footer_color(responder)

    [
      tell(uid, embeds: [embed]),
      global_turn_msg(responder, uid)
    ]
  end

  defp respond({{:cml_draw_turn, cml_draw}, uid, hand, card, conditions}, responder) do
    draw2_cards =
      hand
      |> Enum.filter(fn {_, el} -> el == :draw2 end)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map_join(", ", &"`play #{Card.to_string(&1)}`")

    desc =
      if draw2_cards == "" do
        """
        This turn, you have to draw the #{cml_draw} accumulated cards with `draw` because you \
        don't have any Draw 2 cards to play.
        """
      else
        """
        This turn, you must play a Draw 2 card with #{draw2_cards} or draw the \
        #{cml_draw} accumulated cards with `draw`
        """
      end

    embed =
      %Embed{
        title: "Your turn!",
        description: desc
      }
      |> footer_color(responder)
      |> put_cond_fields(conditions, hand, card, responder)

    [
      tell(uid, embeds: [embed]),
      global_turn_msg(responder, uid)
    ]
  end

  defp respond({:play_card, player, card}, responder) do
    broadcast(responder,
      embeds: [
        %Embed{
          title: "Card played!",
          description: "**#{Discord.uname(player)}** has played **#{Card.to_string(card)}**"
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:drew_card, card, player, can_play}, responder) do
    personal_message =
      case can_play do
        :can_play_drawn ->
          "Use `play #{Card.to_string(card)}` to play this card now or use `pass`."

        :cant_play_drawn ->
          "Since you can't play this card, use `pass`."
      end

    author_message =
      tell(player,
        embeds: [
          %Embed{
            title: "Card drawn",
            description: "You have drawn **#{Card.to_string(card)}**.\n" <> personal_message,
            thumbnail: thumbnail("draw.png")
          }
          |> footer_color(responder)
        ]
      )

    everyone_message =
      broadcast_except(responder, [player],
        embeds: [
          %Embed{
            title: "Card drawn",
            description: "**#{Discord.uname(player)}** has drawn a card from the deck.",
            thumbnail: thumbnail("draw.png")
          }
          |> footer_color(responder)
        ]
      )

    [author_message, everyone_message]
  end

  defp respond({:skip, uid}, responder) do
    broadcast(responder,
      embeds: [
        %Embed{
          title: "Turn skipped!",
          description: "**#{Discord.uname(uid)}**'s turn has been skipped!",
          thumbnail: thumbnail("skip.png")
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond(:play_reversed, responder) do
    broadcast(responder,
      embeds: [
        %Embed{
          title: "Play reversed!",
          description: "The direction of play has been reversed.",
          thumbnail: thumbnail("reverse.png")
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:color_changed, color}, responder) do
    broadcast(responder,
      embeds: [
        %Embed{
          title: "Color changed!",
          description: "The color has changed to **#{color}**.",
          thumbnail: thumbnail("#{color}.png")
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:force_draw, uid, amt}, responder) do
    file =
      case amt do
        2 -> "draw2.png"
        4 -> "draw4.png"
        6 -> "draw6.png"
        _ -> "draw.png"
      end

    broadcast(responder,
      embeds: [
        %Embed{
          title: "Drawn cards",
          description: "**#{Discord.uname(uid)}** has been forced to draw #{amt} cards!",
          thumbnail: thumbnail(file)
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:called_ffc, uid}, responder) do
    broadcast(responder,
      embeds: [
        %Embed{
          title: "FFC",
          description: "***#{Discord.uname(uid)}* has called FFC!**"
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:forgot_ffc_challenge, forgot, challenger}, responder) do
    broadcast(responder,
      embeds: [
        %Embed{
          title: "FFC challenged!",
          description:
            "**#{Discord.uname(forgot)}** forgot to call FFC and **#{Discord.uname(challenger)}** has challenged them!"
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:drop, uid}, responder) do
    broadcast(responder, "*\##{responder.id}* - **#{Discord.uname(uid)}** has dropped from the game.")
  end

  defp respond({:end, {:win, uid}}, responder) do
    {:ok, author} = Discord.get_user(uid)
    author_img_url = User.avatar_url(author, "png")

    broadcast(
      responder,
      embeds: [
        %Embed{
          title: "Victory!",
          description: "**#{Discord.uname(uid)}** has won the game!",
          thumbnail: %Thumbnail{url: author_img_url}
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:wild4_challenge, challenging, challenged, won?}, responder) do
    broadcast(responder,
      embeds: [
        %Embed{
          title: "Wild Draw 4 challenge",
          description: """
          **#{Discord.uname(challenging)}** has challenged the Wild Draw Four played \
          by **#{Discord.uname(challenged)}**, and has #{if won?, do: "won", else: "lost"} \
          the challenge.
          """
        }
        |> footer_color(responder)
      ]
    )
  end

  defp respond({:end, :not_enough_players}, responder) do
    broadcast(
      responder,
      "Game \##{responder.id} has ended as there weren't enough players to continue."
    )
  end

  defp respond(:not_players_turn, _responder) do
    tell(:author, "You can't do this when it's not your turn!")
  end

  defp respond(:dont_have_card, _responder) do
    tell(:author, "You don't have that card.")
  end

  defp respond(:resolve_wild4_challenge, _responder) do
    tell(:author, "You must resolve the Wild Draw 4 challenge.")
  end

  defp respond(:must_play_drawn_card, _responder) do
    tell(:author, "You must play the card you have drawn!")
  end

  defp respond(:called_ffc_before, _responder) do
    tell(:author, "You have already called FFC, you can't do that now!")
  end

  defp respond(:cannot_play_card, _responder) do
    tell(:author, "You can't play that card now. Cards you can play are marked in **bold**.")
  end

  defp respond(:cml_draw_must_draw, _responder) do
    tell(:author, "You must draw or play a Draw 2 card.")
  end

  defp respond(:cannot_ffc_challenge, _responder) do
    tell(:author, "There is nothing to challenge right now!")
  end

  defp respond(:cannot_pass, _responder) do
    tell(:author, "You can't pass if you haven't drawn a card from the deck first.")
  end

  defp respond(:cannot_call_ffc, _responder) do
    tell(:author, "You can't call ffc right now!")
  end

  defp put_cond_fields(embed, conditions, hand, current_card, responder) do
    conditions
    |> Enum.reduce(embed, fn cnd, embed ->
      case cnd do
        :must_draw ->
          Embed.put_field(
            embed,
            "Draw",
            "You can't play any of your cards. Use `draw` to draw one."
          )

        {:forgot_ffc, who} ->
          Embed.put_field(
            embed,
            "Forgot FFC",
            "**#{Discord.uname(who)}** forgot to call FFC. Use `!` to challenge them!"
          )

        _ ->
          embed
      end
    end)
    |> Embed.put_field(
      "Your hand",
      formatted_hand(hand, current_card, responder.game.cml_draw != nil)
    )
  end

  defp formatted_hand(hand, current_card, cml_draw? \\ false) do
    hand
    |> Enum.map(fn card ->
      {Card.to_string(card),
       if(cml_draw?,
         do: Card.can_play_on_cml_draw?(current_card, card),
         else: Card.can_play_on?(current_card, card)
       )}
    end)
    |> Enum.sort_by(fn {card, _} -> card end, :asc)
    |> Enum.map_join(
      " ",
      fn
        {card, true} -> "**__#{card}__**"
        {card, false} -> card
      end
    )
  end

  defp global_turn_msg(responder, uid) do
    broadcast_except(
      responder,
      [uid],
      "-\# ##{responder.id} – **#{Discord.uname(uid)}**'s turn"
    )
  end

  defp format_player_cards({player, card_amt}) do
    card_plural = if card_amt == 1, do: "card", else: "cards"
    "**#{Discord.uname(player)}** – #{card_amt} #{card_plural}"
  end

  defp participants(responder) do
    responder.game.players ++ responder.spectators
  end

  defp broadcast(responder, message) do
    broadcast_to(participants(responder), message)
  end

  defp broadcast_except(responder, except_users, message) do
    broadcast_to(participants(responder) -- except_users, message)
  end

  defp broadcast_to(users, message) do
    {:broadcast_to, users, message}
  end

  defp tell(user, message) do
    {:tell, user, message}
  end

  defp footer_color(embed, responder) do
    embed = Embed.put_footer(embed, "Game \##{responder.id}")

    if embed.color == nil do
      Embed.put_color(embed, Application.fetch_env!(:ffc_ex, :color))
    else
      embed
    end
  end

  defp thumbnail(name) do
    %Thumbnail{url: "https://vrabbers.github.io/ffc_ex/resources/#{name}"}
  end
end
