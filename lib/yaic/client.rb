# frozen_string_literal: true

module Yaic
  class Client
    STALE_TIMEOUT = 180
    DEFAULT_CONNECT_TIMEOUT = 30
    DEFAULT_OPERATION_TIMEOUT = 10
    MAX_HOST_LENGTH = 63

    EVENT_MAP = {
      "PRIVMSG" => :message,
      "NOTICE" => :notice,
      "JOIN" => :join,
      "PART" => :part,
      "QUIT" => :quit,
      "KICK" => :kick,
      "NICK" => :nick,
      "TOPIC" => :topic,
      "MODE" => :mode
    }.freeze

    PREFIX_MODES = {
      "@" => :op,
      "+" => :voice,
      "%" => :halfop,
      "~" => :owner,
      "&" => :admin
    }.freeze

    attr_reader :server

    def state
      @monitor.synchronize { @state }
    end

    def isupport
      @monitor.synchronize { @isupport.dup }
    end

    def last_received_at
      @monitor.synchronize { @last_received_at }
    end

    def disconnect_reason
      @monitor.synchronize { @disconnect_reason }
    end

    def channels
      @monitor.synchronize { @channels.dup }
    end

    def initialize(port:, host: nil, nick: nil, user: nil, realname: nil, password: nil, ssl: false, verify_ssl: true, server: nil, nickname: nil, username: nil, verbose: false, stale_timeout: STALE_TIMEOUT)
      @server = server || host
      @port = port
      @nick = nickname || nick
      @user = username || user || @nick
      @realname = realname || @nick
      @password = password
      @ssl = ssl
      @verify_ssl = verify_ssl
      @verbose = verbose
      @stale_timeout = stale_timeout

      @socket = nil
      @state = :disconnected
      @isupport = {}
      @nick_attempts = 0
      @last_received_at = nil
      @last_received_clock = nil
      @ping_sent_clock = nil
      @disconnect_reason = nil
      @handlers = {}
      @channels = {}
      @pending_names = {}
      @pending_whois = {}
      @pending_whois_complete = {}
      @pending_who_results = {}
      @pending_who_complete = {}
      @pending_ison = nil
      @pending_ison_complete = false
      @read_thread = nil
      @monitor = Monitor.new
    end

    def connect(timeout: DEFAULT_CONNECT_TIMEOUT)
      log "Connecting to #{@server}:#{@port}#{" (SSL)" if @ssl}..."
      sock = @monitor.synchronize do
        @disconnect_reason = nil
        @last_received_at = nil
        @last_received_clock = nil
        @ping_sent_clock = nil
        @socket ||= Socket.new(@server, @port, ssl: @ssl, verify_ssl: @verify_ssl)
      end
      sock.connect
      send_registration
      set_state(:registering)
      start_read_loop
      wait_until(timeout: timeout) { connected? }
      log "Connected"
    end

    def connected?
      @monitor.synchronize { @state == :connected }
    end

    def disconnect
      close_connection(nil)
      join_read_thread
    end

    def handle_message(message)
      @monitor.synchronize do
        @last_received_at = Time.now
        @last_received_clock = clock
      end

      case message.command
      when "PING"
        handle_ping(message)
      when "ERROR"
        handle_server_error(message)
      when "001"
        handle_rpl_welcome(message)
      when "005"
        handle_rpl_isupport(message)
      when "433"
        handle_err_nicknameinuse(message)
      when "JOIN"
        handle_join(message)
      when "PART"
        handle_part(message)
      when "QUIT"
        handle_quit(message)
      when "NICK"
        handle_nick(message)
      when "KICK"
        handle_kick(message)
      when "TOPIC"
        handle_topic(message)
      when "332"
        handle_rpl_topic(message)
      when "333"
        handle_rpl_topicwhotime(message)
      when "353"
        handle_rpl_namreply(message)
      when "366"
        handle_rpl_endofnames(message)
      when "MODE"
        handle_mode(message)
      when "352"
        handle_rpl_whoreply(message)
      when "315"
        handle_rpl_endofwho(message)
      when "311"
        handle_rpl_whoisuser(message)
      when "319"
        handle_rpl_whoischannels(message)
      when "312"
        handle_rpl_whoisserver(message)
      when "317"
        handle_rpl_whoisidle(message)
      when "330"
        handle_rpl_whoisaccount(message)
      when "301"
        handle_rpl_away(message)
      when "318"
        handle_rpl_endofwhois(message)
      when "303"
        handle_rpl_ison(message)
      end

      emit_events(message)
    end

    def connection_stale?
      @monitor.synchronize do
        return false if @last_received_at.nil?
        Time.now - @last_received_at > @stale_timeout
      end
    end

    def on(event_type, &block)
      @monitor.synchronize do
        @handlers[event_type] ||= []
        @handlers[event_type] << block
      end
      self
    end

    def off(event_type)
      @monitor.synchronize do
        @handlers.delete(event_type)
      end
      self
    end

    def privmsg(target, text)
      max = MessageSplitter.max_text_bytes(line_length: line_length, command: "PRIVMSG", target: target, prefix_length: source_prefix_length)
      parts = MessageSplitter.split(text, max_bytes: max)
      parts.each do |part|
        message = Message.new(command: "PRIVMSG", params: [target, part])
        write(message.to_s)
      end
      parts
    end

    alias_method :msg, :privmsg

    def notice(target, text)
      max = MessageSplitter.max_text_bytes(line_length: line_length, command: "NOTICE", target: target, prefix_length: source_prefix_length)
      parts = MessageSplitter.split(text, max_bytes: max)
      parts.each do |part|
        message = Message.new(command: "NOTICE", params: [target, part])
        write(message.to_s)
      end
      parts
    end

    def join(channel, key = nil, timeout: DEFAULT_OPERATION_TIMEOUT)
      log "Joining #{channel}..."
      params = key ? [channel, key] : [channel]
      message = Message.new(command: "JOIN", params: params)
      write(message.to_s)
      wait_until(timeout: timeout) { channel_joined?(channel) }
      log "Joined #{channel}"
    end

    def part(channel, reason = nil, timeout: DEFAULT_OPERATION_TIMEOUT)
      log "Parting #{channel}..."
      params = reason ? [channel, reason] : [channel]
      message = Message.new(command: "PART", params: params)
      write(message.to_s)
      wait_until(timeout: timeout) { !channel_joined?(channel) }
      log "Parted #{channel}"
    end

    def quit(reason = nil)
      return unless transition_to_disconnected(reason)

      params = reason ? [reason] : []
      begin
        socket&.write(Message.new(command: "QUIT", params: params).to_s)
      rescue ConnectionError
        nil
      end
      join_read_thread
      finish_disconnect(reason)
      log "Disconnected"
    end

    def nick(new_nick = nil, timeout: DEFAULT_OPERATION_TIMEOUT)
      return @monitor.synchronize { @nick } if new_nick.nil?

      old_nick = @monitor.synchronize { @nick }
      message = Message.new(command: "NICK", params: [new_nick])
      write(message.to_s)
      wait_until(timeout: timeout) { @monitor.synchronize { @nick } != old_nick }
    end

    def topic(channel, new_topic = nil)
      params = new_topic.nil? ? [channel] : [channel, new_topic]
      message = Message.new(command: "TOPIC", params: params)
      write(message.to_s)
    end

    def kick(channel, nick, reason = nil)
      params = reason ? [channel, nick, reason] : [channel, nick]
      message = Message.new(command: "KICK", params: params)
      write(message.to_s)
    end

    def names(channel)
      message = Message.new(command: "NAMES", params: [channel])
      write(message.to_s)
    end

    def mode(target, modes = nil, *args)
      params = [target]
      params << modes if modes
      params.concat(args) unless args.empty?
      message = Message.new(command: "MODE", params: params)
      write(message.to_s)
    end

    def who(mask, timeout: DEFAULT_OPERATION_TIMEOUT)
      log "Sending WHO #{mask}..."
      @monitor.synchronize do
        @pending_who_results[mask] = []
        @pending_who_complete[mask] = false
      end

      message = Message.new(command: "WHO", params: [mask])
      write(message.to_s)

      wait_until(timeout: timeout) { @monitor.synchronize { @pending_who_complete[mask] } }

      @monitor.synchronize do
        results = @pending_who_results.delete(mask)
        log "WHO complete (#{results.size} results)"
        results
      end
    ensure
      @monitor.synchronize { @pending_who_complete.delete(mask) }
    end

    def whois(nick, timeout: DEFAULT_OPERATION_TIMEOUT)
      log "Sending WHOIS #{nick}..."
      @monitor.synchronize { @pending_whois_complete[nick] = false }

      message = Message.new(command: "WHOIS", params: [nick])
      write(message.to_s)

      wait_until(timeout: timeout) { @monitor.synchronize { @pending_whois_complete[nick] } }

      @monitor.synchronize do
        result = @pending_whois.delete(nick)
        log "WHOIS complete"
        result
      end
    ensure
      @monitor.synchronize { @pending_whois_complete.delete(nick) }
    end

    def raw(command)
      write(command)
    end

    def ison(*nicks, timeout: DEFAULT_OPERATION_TIMEOUT)
      nicks = nicks.flatten
      return [] if nicks.empty?

      log "Sending ISON #{nicks.join(" ")}..."
      @monitor.synchronize do
        @pending_ison = nil
        @pending_ison_complete = false
      end

      message = Message.new(command: "ISON", params: [nicks.join(" ")])
      write(message.to_s)

      wait_until(timeout: timeout) { @monitor.synchronize { @pending_ison_complete } }

      @monitor.synchronize do
        result = @pending_ison || []
        log "ISON complete (#{result.size} online)"
        result
      end
    ensure
      @monitor.synchronize { @pending_ison_complete = false }
    end

    private

    def socket
      @monitor.synchronize { @socket }
    end

    def line_length
      @monitor.synchronize do
        value = @isupport["LINELEN"]
        value ? value.to_i : 512
      end
    end

    def source_prefix_length
      @monitor.synchronize do
        @nick.bytesize + @user.bytesize + MAX_HOST_LENGTH + 4
      end
    end

    def log(message)
      return unless @verbose
      warn "[YAIC] #{message}"
    end

    def set_state(new_state)
      @monitor.synchronize { @state = new_state }
    end

    def channel_joined?(channel)
      @monitor.synchronize { @channels.key?(channel) }
    end

    def wait_until(timeout:)
      deadline = Time.now + timeout
      until yield
        raise ConnectionError, disconnect_reason || "Not connected" if state == :disconnected
        raise Yaic::TimeoutError, "Operation timed out after #{timeout} seconds" if Time.now > deadline
        sleep 0.01
      end
    end

    def write(line)
      sock = socket
      raise ConnectionError, "Not connected" unless sock

      sock.write(line)
    rescue ConnectionError => e
      connection_lost(e.message)
      raise
    end

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def transition_to_disconnected(reason)
      @monitor.synchronize do
        return false if @state == :disconnected

        @state = :disconnected
        @disconnect_reason = reason
        true
      end
    end

    def finish_disconnect(reason)
      socket&.disconnect
      @monitor.synchronize { @channels.clear }
      emit(:disconnect, nil, reason: reason)
    end

    def close_connection(reason)
      return false unless transition_to_disconnected(reason)

      finish_disconnect(reason)
      true
    end

    def connection_lost(reason)
      log "Connection lost: #{reason}" if close_connection(reason)
    end

    def join_read_thread
      thread = @read_thread
      thread.join(1) if thread && thread != Thread.current
    end

    def start_read_loop
      @read_thread = Thread.new do
        loop do
          break if state == :disconnected
          process_incoming
        end
      end
    end

    def process_incoming
      raw = socket.read
      if raw
        message = Message.parse(raw)
        handle_message(message) if message
      else
        check_keepalive
        socket.wait_readable(keepalive_tick)
      end
    rescue ConnectionError => e
      connection_lost(e.message)
    rescue => e
      emit(:error, nil, exception: e)
    end

    def keepalive_tick
      [@stale_timeout / 4.0, 1].min
    end

    def check_keepalive
      action = @monitor.synchronize do
        next if @state != :connected || @last_received_clock.nil?

        now = clock
        half = @stale_timeout / 2.0
        if @ping_sent_clock && @ping_sent_clock > @last_received_clock
          :timeout if now - @ping_sent_clock > half
        elsif now - @last_received_clock > half
          @ping_sent_clock = now
          :ping
        end
      end

      case action
      when :ping
        write(Message.new(command: "PING", params: ["yaic"]).to_s)
      when :timeout
        connection_lost("Ping timeout: no response from server in #{@stale_timeout} seconds")
      end
    end

    def send_registration
      if @password
        write(Registration.pass_message(@password).to_s)
      end
      write(Registration.nick_message(@nick).to_s)
      write(Registration.user_message(@user, @realname).to_s)
    end

    def handle_rpl_welcome(message)
      @monitor.synchronize do
        @nick = message.params[0] if message.params[0]
      end
      set_state(:connected)
    end

    def handle_rpl_isupport(message)
      @monitor.synchronize do
        message.params[1..-2].each do |param|
          next unless param

          if param.include?("=")
            key, value = param.split("=", 2)
            @isupport[key] = value
          else
            @isupport[param] = true
          end
        end
      end
    end

    def handle_err_nicknameinuse(_message)
      new_nick = @monitor.synchronize do
        next unless @state == :registering

        @nick_attempts += 1
        @nick = "#{@nick.sub(/_+$/, "")}#{"_" * @nick_attempts}"
      end
      write(Registration.nick_message(new_nick).to_s) if new_nick
    end

    def handle_ping(message)
      token = message.params[0]
      pong = Message.new(command: "PONG", params: [token])
      write(pong.to_s)
    end

    def handle_server_error(message)
      connection_lost(message.params.last || "Server closed the connection")
    end

    def handle_join(message)
      channel_name = message.params[0]
      joiner_nick = message.source&.nick
      return unless joiner_nick && channel_name

      @monitor.synchronize do
        if joiner_nick == @nick
          @channels[channel_name] = Channel.new(channel_name)
        elsif (channel = @channels[channel_name])
          channel.users[joiner_nick] = Set.new
        end
      end
    end

    def handle_part(message)
      channel_name = message.params[0]
      parter_nick = message.source&.nick
      return unless parter_nick && channel_name

      @monitor.synchronize do
        if parter_nick == @nick
          @channels.delete(channel_name)
        else
          channel = @channels[channel_name]
          channel&.users&.delete(parter_nick)
        end
      end
    end

    def handle_quit(message)
      quitter_nick = message.source&.nick
      return unless quitter_nick

      @monitor.synchronize do
        @channels.each_value do |channel|
          channel.users.delete(quitter_nick)
        end
      end
    end

    def handle_nick(message)
      old_nick = message.source&.nick
      new_nick = message.params[0]
      return unless old_nick && new_nick

      @monitor.synchronize do
        if old_nick == @nick
          @nick = new_nick
        end

        @channels.each_value do |channel|
          if channel.users.key?(old_nick)
            user_data = channel.users.delete(old_nick)
            channel.users[new_nick] = user_data
          end
        end
      end
    end

    def handle_kick(message)
      channel_name = message.params[0]
      kicked_nick = message.params[1]
      return unless channel_name && kicked_nick

      @monitor.synchronize do
        if kicked_nick == @nick
          @channels.delete(channel_name)
        else
          channel = @channels[channel_name]
          channel&.users&.delete(kicked_nick)
        end
      end
    end

    def handle_topic(message)
      channel_name = message.params[0]
      topic_text = message.params[1]
      setter_nick = message.source&.nick
      return unless channel_name

      @monitor.synchronize do
        channel = @channels[channel_name]
        channel&.set_topic(topic_text, setter_nick)
      end
    end

    def handle_rpl_topic(message)
      channel_name = message.params[1]
      topic_text = message.params[2]
      return unless channel_name

      @monitor.synchronize do
        channel = @channels[channel_name]
        channel&.set_topic(topic_text)
      end
    end

    def handle_rpl_topicwhotime(message)
      channel_name = message.params[1]
      setter = message.params[2]
      time_str = message.params[3]
      return unless channel_name && setter && time_str

      @monitor.synchronize do
        channel = @channels[channel_name]
        channel&.set_topic(channel&.topic, setter, Time.at(time_str.to_i))
      end
    end

    def handle_rpl_namreply(message)
      channel_name = message.params[2]
      users_str = message.params[3]
      return unless channel_name && users_str

      @monitor.synchronize do
        @pending_names[channel_name] ||= {}

        users_str.split.each do |user_entry|
          nick, modes = parse_user_with_prefix(user_entry)
          @pending_names[channel_name][nick] = modes
        end
      end
    end

    def handle_rpl_endofnames(message)
      channel_name = message.params[1]
      return unless channel_name

      pending = nil
      @monitor.synchronize do
        channel = @channels[channel_name]
        pending = @pending_names.delete(channel_name) || {}

        if channel
          pending.each do |nick, modes|
            channel.users[nick] = modes
          end
        end
      end

      emit(:names, message, channel: channel_name, users: pending)
    end

    def handle_mode(message)
      target = message.params[0]
      return unless target

      modes_str = message.params[1]
      return unless modes_str

      @monitor.synchronize do
        channel = @channels[target]
        return unless channel

        params = message.params[2..] || []
        param_idx = 0

        adding = true
        modes_str.each_char do |char|
          case char
          when "+"
            adding = true
          when "-"
            adding = false
          when "o", "v", "h", "a", "q"
            nick = params[param_idx]
            param_idx += 1
            apply_user_mode(channel, nick, char, adding) if nick
          when "k"
            if adding
              channel.modes[:key] = params[param_idx]
              param_idx += 1
            else
              channel.modes.delete(:key)
            end
          when "l"
            if adding
              channel.modes[:limit] = params[param_idx].to_i
              param_idx += 1
            else
              channel.modes.delete(:limit)
            end
          when "m"
            channel.modes[:moderated] = adding ? true : nil
            channel.modes.delete(:moderated) unless adding
          when "i"
            channel.modes[:invite_only] = adding ? true : nil
            channel.modes.delete(:invite_only) unless adding
          when "t"
            channel.modes[:topic_protected] = adding ? true : nil
            channel.modes.delete(:topic_protected) unless adding
          when "n"
            channel.modes[:no_external] = adding ? true : nil
            channel.modes.delete(:no_external) unless adding
          when "s"
            channel.modes[:secret] = adding ? true : nil
            channel.modes.delete(:secret) unless adding
          when "p"
            channel.modes[:private] = adding ? true : nil
            channel.modes.delete(:private) unless adding
          when "b"
            param_idx += 1
          end
        end
      end
    end

    def handle_rpl_whoreply(message)
      channel = message.params[1]
      user = message.params[2]
      host = message.params[3]
      server = message.params[4]
      nick = message.params[5]
      flags = message.params[6]
      hopcount_realname = message.params[7]

      away = flags&.include?("G") || false
      realname = hopcount_realname&.sub(/^\d+\s*/, "") || ""

      @monitor.synchronize do
        @pending_who_results.each_key do |mask|
          if who_reply_matches_mask?(mask, channel, nick)
            result = WhoResult.new(
              channel: channel,
              user: user,
              host: host,
              server: server,
              nick: nick,
              away: away,
              realname: realname
            )
            @pending_who_results[mask] << result
          end
        end
      end

      emit(:who, message, channel: channel, user: user, host: host, server: server,
        nick: nick, away: away, realname: realname)
    end

    def handle_rpl_endofwho(message)
      mask = message.params[1]
      @monitor.synchronize do
        @pending_who_complete[mask] = true if @pending_who_complete.key?(mask)
      end
    end

    def who_reply_matches_mask?(mask, channel, nick)
      if mask.start_with?("#")
        channel.casecmp?(mask)
      else
        nick.casecmp?(mask)
      end
    end

    def handle_rpl_whoisuser(message)
      nick = message.params[1]
      user = message.params[2]
      host = message.params[3]
      realname = message.params[5]

      @monitor.synchronize do
        @pending_whois[nick] = WhoisResult.new(nick: nick)
        @pending_whois[nick].user = user
        @pending_whois[nick].host = host
        @pending_whois[nick].realname = realname
      end
    end

    def handle_rpl_whoischannels(message)
      nick = message.params[1]
      channels_str = message.params[2]

      @monitor.synchronize do
        return unless @pending_whois[nick] && channels_str

        channels_str.split.each do |chan|
          channel = chan.gsub(/^[@+%~&]+/, "")
          @pending_whois[nick].channels << channel
        end
      end
    end

    def handle_rpl_whoisserver(message)
      nick = message.params[1]
      server = message.params[2]

      @monitor.synchronize do
        return unless @pending_whois[nick]
        @pending_whois[nick].server = server
      end
    end

    def handle_rpl_whoisidle(message)
      nick = message.params[1]
      idle = message.params[2]&.to_i
      signon = message.params[3]&.to_i

      @monitor.synchronize do
        return unless @pending_whois[nick]
        @pending_whois[nick].idle = idle
        @pending_whois[nick].signon = signon ? Time.at(signon) : nil
      end
    end

    def handle_rpl_whoisaccount(message)
      nick = message.params[1]
      account = message.params[2]

      @monitor.synchronize do
        return unless @pending_whois[nick]
        @pending_whois[nick].account = account
      end
    end

    def handle_rpl_away(message)
      nick = message.params[1]
      away_msg = message.params[2]

      @monitor.synchronize do
        return unless @pending_whois[nick]
        @pending_whois[nick].away = away_msg
      end
    end

    def handle_rpl_endofwhois(message)
      nick = message.params[1]
      result = nil
      @monitor.synchronize do
        @pending_whois_complete[nick] = true if @pending_whois_complete.key?(nick)
        result = @pending_whois[nick]
      end
      emit(:whois, message, result: result)
    end

    def handle_rpl_ison(message)
      nicks_str = message.params[1] || ""
      online_nicks = nicks_str.split

      @monitor.synchronize do
        @pending_ison = online_nicks
        @pending_ison_complete = true
      end

      emit(:ison, message, nicks: online_nicks)
    end

    def apply_user_mode(channel, nick, mode_char, adding)
      return unless channel.users.key?(nick)

      mode_sym = case mode_char
      when "o" then :op
      when "v" then :voice
      when "h" then :halfop
      when "a" then :admin
      when "q" then :owner
      end
      return unless mode_sym

      if adding
        channel.users[nick] << mode_sym
      else
        channel.users[nick].delete(mode_sym)
      end
    end

    def parse_user_with_prefix(user_entry)
      modes = Set.new
      nick = user_entry

      while nick.length > 0 && PREFIX_MODES.key?(nick[0])
        modes << PREFIX_MODES[nick[0]]
        nick = nick[1..]
      end

      [nick, modes]
    end

    def emit_events(message)
      emit(:raw, message, message: message)

      event_type = determine_event_type(message)
      return unless event_type

      attributes = build_event_attributes(event_type, message)
      emit(event_type, message, **attributes)
    end

    def emit(event_type, message, **attributes)
      handlers = @monitor.synchronize { @handlers[event_type]&.dup }
      return unless handlers

      event = Event.new(type: event_type, message: message, **attributes)
      handlers.each do |handler|
        handler.call(event)
      rescue => e
        warn "Event handler error: #{e.message}"
      end
    end

    def determine_event_type(message)
      return EVENT_MAP[message.command] if EVENT_MAP.key?(message.command)

      if message.command == "001"
        :connect
      elsif message.command == "332"
        :topic
      elsif message.command.match?(/\A[45]\d\d\z/)
        :error
      end
    end

    def build_event_attributes(event_type, message)
      case event_type
      when :connect
        {server: message.source&.raw}
      when :message, :notice
        {source: message.source, target: message.params[0], text: message.params[1]}
      when :join
        {channel: message.params[0], user: message.source}
      when :part
        {channel: message.params[0], user: message.source, reason: message.params[1]}
      when :quit
        {user: message.source, reason: message.params[0]}
      when :kick
        {channel: message.params[0], user: message.params[1], by: message.source, reason: message.params[2]}
      when :nick
        {old_nick: message.source&.nick, new_nick: message.params[0]}
      when :topic
        if message.command == "332"
          {channel: message.params[1], topic: message.params[2], setter: nil}
        else
          {channel: message.params[0], topic: message.params[1], setter: message.source}
        end
      when :mode
        {target: message.params[0], modes: message.params[1], args: message.params[2..]}
      when :error
        {numeric: message.command.to_i, message: message.params.last, params: message.params}
      else
        {}
      end
    end
  end
end
