module Mcpctl
  # Turns servers.yml into the entries each client expects. Pure: no I/O,
  # no keychain access — secrets only ever appear as `mcpctl` indirections.
  # The one look at the file system — the directories Claude Code keys a
  # project under (Paths.project_dirs) — is injected.
  class Renderer
    ENTRY_INDENT = "    "
    BLOCK_INDENT = "  "

    def initialize(@config : Config, @home : String, @mcpctl : String,
                   @directories : Proc(String, Array(String)) = ->(entry : String) { Paths.project_dirs(entry) })
    end

    # Shape stored by `claude mcp add-json` (verified: stored verbatim).
    # Disabled servers are left out — Claude Code has no user-scope "disabled" state.
    # The servers of a project group are left out: they go to #claude_local.
    def claude : Hash(String, JSON::Any)
      entries = {} of String => JSON::Any
      @config.groups.each do |group, members|
        add_claude_entries(entries, group, members) unless @config.projects.has_key?(group)
      end
      entries
    end

    # Directory -> the entries of the groups `projects:` declares for it, at
    # Claude Code's local scope. That scope is keyed by the exact directory
    # (a subdirectory does not inherit it): `~/` is expanded and the path
    # normalized, so a trailing slash does not make a second key.
    def claude_local : Hash(String, Hash(String, JSON::Any))
      local = {} of String => Hash(String, JSON::Any)
      @empty_patterns.clear
      @config.projects.each do |group, dirs|
        dirs.each do |dir|
          keys = directories(dir)
          @empty_patterns << "projects.#{group}: #{expand(dir)}" if keys.empty?
          keys.each { |key| add_claude_entries(local[key] ||= {} of String => JSON::Any, group, @config.groups[group]) }
        end
      end
      local
    end

    # The patterns the last #claude_local found no git repository under: their
    # directory exists, so nothing is refused, but they reach no session.
    getter empty_patterns = [] of String

    # The pattern is kept off the normalization, which would fold `/**` away.
    private def directories(dir : String) : Array(String)
      pattern = dir.ends_with?(Config::PATTERN)
      base = Path.new(expand(pattern ? dir.rchop(Config::PATTERN) : dir)).normalize.to_s
      @directories.call(pattern ? "#{base}#{Config::PATTERN}" : base)
    end

    private def add_claude_entries(entries : Hash(String, JSON::Any), group : String, members : Hash(String, Server)) : Nil
      members.each do |name, server|
        next unless server.claude? && server.enabled?

        exposed = Config.exposed_name(group, name)
        entries[exposed] = claude_entry(exposed, server)
      end
    end

    def zed : Hash(String, JSON::Any)
      entries = {} of String => JSON::Any
      @config.servers.each { |name, server| entries[name] = zed_entry(name, server) if server.zed? }
      @config.zed_raw.each { |name, raw| entries[name] = JSON.parse(raw.to_json) }
      entries
    end

    # Value of `context_servers`, ready to be spliced at depth one of settings.json.
    def zed_block : String
      entries = zed
      lines = ["{"]
      entries.each_with_index do |(name, entry), index|
        @config.servers[name]?.try(&.note).try(&.each_line(chomp: true) { |line| lines << "#{ENTRY_INDENT}// #{line}".rstrip })
        body = entry.to_pretty_json(indent: "  ").gsub("\n", "\n#{ENTRY_INDENT}")
        lines << "#{ENTRY_INDENT}#{name.to_json}: #{body}#{index < entries.size - 1 ? "," : ""}"
      end
      lines << "#{BLOCK_INDENT}}"
      lines.join("\n")
    end

    private def claude_entry(name : String, server : Server) : JSON::Any
      entry = {} of String => JSON::Any
      if url = server.url
        entry["type"] = JSON::Any.new("http")
        entry["url"] = JSON::Any.new(url)
        entry["headers"] = string_map(server.headers) unless server.headers.empty?
        entry["headersHelper"] = JSON::Any.new("#{@mcpctl} headers") unless server.secret_headers.empty?
      else
        entry["type"] = JSON::Any.new("stdio")
        stdio_fields(entry, name, server)
        # Claude Code stores an absent args as `[]` (claude 2.1.285): match it,
        # or every sync would report this entry as changed.
        entry["args"] ||= JSON::Any.new([] of JSON::Any)
      end
      JSON::Any.new(entry)
    end

    private def zed_entry(name : String, server : Server) : JSON::Any
      entry = {} of String => JSON::Any
      entry["enabled"] = JSON::Any.new(false) unless server.enabled?
      url = server.url
      if url && server.secret_headers.empty?
        entry["url"] = JSON::Any.new(url)
        entry["headers"] = string_map(server.headers) unless server.headers.empty?
      else
        # Zed cannot read a secret: HTTP servers with one go through the mcp-remote bridge.
        stdio_fields(entry, name, server)
      end
      JSON::Any.new(entry)
    end

    private def stdio_fields(entry : Hash(String, JSON::Any), name : String, server : Server) : Nil
      if server.secret?
        entry["command"] = JSON::Any.new(@mcpctl)
        entry["args"] = JSON::Any.new(["launch", name].map { |arg| JSON::Any.new(arg) })
      elsif command = server.command
        entry["command"] = JSON::Any.new(expand(command))
        entry["args"] = JSON::Any.new(server.args.map { |arg| JSON::Any.new(expand(arg)) }) unless server.args.empty?
        entry["env"] = string_map(server.env) unless server.env.empty?
      end
    end

    private def string_map(hash : Hash(String, String)) : JSON::Any
      JSON::Any.new(hash.transform_values { |v| JSON::Any.new(v) })
    end

    private def expand(path : String) : String
      Paths.expand(path, home: @home)
    end
  end
end
