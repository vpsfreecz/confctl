require 'uri'
require 'confctl/flake_lock'
require 'confctl/inputs/lock_graph'
require 'confctl/inputs/git_compare'

module ConfCtl
  module Inputs
    class ForwardGuard
      Result = Struct.new(:status, :changes, :issues, :rejections) do
        def success? = %i[unchanged updated].include?(status)
        def rejected? = status == :rejected
        def error? = status == :error
        def behind_only? = rejected? && !rejections.empty? && rejections.all? { |r| r.kind == :behind }
      end

      Change = Struct.new(:path, :old_node, :new_node) do
        def old_rev = old_node&.dig('locked', 'rev')
        def new_rev = new_node&.dig('locked', 'rev')
      end

      Rejection = Struct.new(:kind, :path, :old_rev, :new_rev)
      Source = Struct.new(:url, :identity)

      GITHUB_NAME = /\A[A-Za-z0-9_.-]+\z/
      GIT_REVISION_METADATA = %w[rev narHash lastModified revCount].freeze
      GIT_STRING_ATTRIBUTES = %w[ref dir name keytype publicKey publicKeys narHash].freeze
      GIT_BOOLEAN_ATTRIBUTES = %w[submodules lfs exportIgnore shallow allRefs verifyCommit].freeze
      GIT_INTEGER_ATTRIBUTES = %w[lastModified revCount].freeze
      GIT_ATTRIBUTES = (%w[type url rev] + GIT_STRING_ATTRIBUTES + GIT_BOOLEAN_ATTRIBUTES + GIT_INTEGER_ATTRIBUTES).freeze

      GIT_SCHEMES = %w[http https ssh git file ftp ftps].freeze
      GIT_HOST = /\A(?:\[[0-9a-f:.]+\]|[a-z0-9_][a-z0-9_-]*(?:\.[a-z0-9_-]+)*\.?)\z/i
      SSH_USERNAME = /\A[a-z0-9_][a-z0-9_.-]*\z/i
      AMBIGUOUS_PATH = %r{//|/(?:\.|%2e){1,2}(?:/|\z)|%(?:[01][0-9a-f]|2f|5c|7f)}i
      AMBIGUOUS_NETWORK_ESCAPE = /%(?:23|25|3f)/i

      class UnsupportedSource < StandardError; end

      def initialize(provider: GitCompare.new)
        @provider = provider
      end

      def validate(old_lock, candidate_lock, inputs: nil)
        old_entries = LockGraph.new(old_lock).entries
        new_entries = LockGraph.new(candidate_lock).entries
        paths = old_entries.keys | new_entries.keys
        selected = inputs || paths.reject { |path| path.include?('/') }
        if inputs
          unknown = inputs - old_entries.keys
          raise LockGraph::Error, "Unknown input '#{unknown.first}' in baseline" unless unknown.empty?
        end

        changes = []
        rejected = []
        rejections = []
        errors = []
        cache = {}

        paths.sort.each do |path|
          old_entry = old_entries[path]
          new_entry = new_entries[path]
          if selected.include?(path) && old_entry && new_entry && old_entry.terminal_path != new_entry.terminal_path
            raise LockGraph::Error, "selected input '#{path}' now resolves to a different target; retry from a fresh baseline"
          end

          old_node = old_entry&.node
          new_node = new_entry&.node
          next if same_source?(old_node, new_node)

          change = Change.new(path: path, old_node: old_node, new_node: new_node)
          changes << change
          # Keep the full diff for installation and reporting, even for dependency-only updates.
          check_change(change, rejected, rejections, cache) if selected.include?(path)
        rescue UnsupportedSource, GitCompare::Error => e
          errors << "#{path}: #{e.message}"
        end

        status = if !errors.empty?
                   :error
                 elsif !rejected.empty?
                   :rejected
                 elsif changes.empty?
                   :unchanged
                 else
                   :updated
                 end
        Result.new(status: status, changes: changes, issues: errors + rejected, rejections: rejections)
      rescue LockGraph::Error => e
        Result.new(status: :error, changes: [], issues: [e.message], rejections: [])
      end

      protected

      def same_source?(old_node, new_node)
        old_node && new_node && old_node['locked'].eql?(new_node['locked']) &&
          old_node.fetch('flake', true) == new_node.fetch('flake', true)
      end

      def check_change(change, rejected, rejections, cache)
        if change.new_node.nil?
          reject_change(change, :removed, "#{change.path}: previously reachable dependency was removed", rejected, rejections)
          return
        end

        new_source = source(change.new_node)
        return if change.old_node.nil?

        old_source = source(change.old_node)
        if old_source.identity != new_source.identity || change.old_node.fetch('flake', true) != change.new_node.fetch('flake', true)
          reject_change(change, :source_changed, "#{change.path}: source or extraction attributes changed; manual review required", rejected, rejections)
          return
        end

        if change.old_rev == change.new_rev
          reject_change(change, :revision_metadata_changed, "#{change.path}: locked attributes changed at the same revision", rejected, rejections)
          return
        end

        key = [new_source.url, change.old_rev, change.new_rev]
        outcome = cache.fetch(key) do
          cache[key] = begin
            @provider.compare(url: new_source.url, old_rev: change.old_rev, new_rev: change.new_rev)
          rescue GitCompare::Error => e
            e
          end
        end
        raise outcome if outcome.is_a?(GitCompare::Error)

        return if outcome == :ahead

        unless %i[behind diverged].include?(outcome)
          raise GitCompare::Error, 'Unknown ancestry comparison outcome'
        end

        reject_change(change, outcome, "#{change.path}: #{change.old_rev} -> #{change.new_rev} is #{outcome}", rejected, rejections)
      end

      def reject_change(change, kind, message, rejected, rejections)
        rejected << message
        rejections << Rejection.new(kind: kind, path: change.path, old_rev: change.old_rev, new_rev: change.new_rev)
      end

      def source(node)
        locked = node['locked']
        case locked['type']
        when 'github' then github_source(locked)
        when 'git' then git_source(locked)
        else
          raise UnsupportedSource, 'Changed dependency is not a supported Git source'
        end
      end

      def github_source(locked)
        unless [nil, 'github.com'].include?(locked['host']) &&
               %w[owner repo].all? do |key|
                 value = locked[key]
                 value.is_a?(String) && value.ascii_only? && GITHUB_NAME.match?(value) && !%w[. ..].include?(value)
               end
          raise UnsupportedSource, 'Changed dependency is not a supported github.com source'
        end

        validate_revision!(locked['rev'])

        allowed = %w[type owner repo host rev narHash lastModified dir]
        unless (locked.keys - allowed).empty? &&
               (!locked.has_key?('dir') || locked['dir'].is_a?(String)) &&
               (!locked.has_key?('narHash') || locked['narHash'].is_a?(String)) &&
               (!locked.has_key?('lastModified') || locked['lastModified'].is_a?(Integer))
          raise UnsupportedSource, 'Unsupported GitHub source attributes'
        end

        identity = locked.except('rev', 'narHash', 'lastModified').merge(
          'owner' => locked['owner'].downcase, 'repo' => locked['repo'].downcase, 'host' => 'github.com'
        )
        # Preserve the exact URL used by existing mirrors and changelogs.
        Source.new(url: "https://github.com/#{locked['owner']}/#{locked['repo']}", identity: identity)
      end

      def git_source(locked)
        validate_revision!(locked['rev'])
        url = git_clone_url(locked['url'])
        raise UnsupportedSource, 'Changed Git dependency requires a supported, unambiguous Git repository URL' unless url

        unless (locked.keys - GIT_ATTRIBUTES).empty? &&
               GIT_STRING_ATTRIBUTES.all? { |key| !locked.has_key?(key) || locked[key].is_a?(String) } &&
               GIT_BOOLEAN_ATTRIBUTES.all? { |key| !locked.has_key?(key) || [true, false].include?(locked[key]) } &&
               GIT_INTEGER_ATTRIBUTES.all? { |key| !locked.has_key?(key) || (locked[key].is_a?(Integer) && locked[key] >= 0) }
          raise UnsupportedSource, 'Unsupported Git source attributes'
        end

        Source.new(url: url, identity: locked.except(*GIT_REVISION_METADATA))
      end

      def git_clone_url(value)
        return unless value.is_a?(String) && value.ascii_only? && !value.match?(/[[:cntrl:]]/)

        url = FlakeLock.git_clone_url(value)
        # Inspect the raw parts so empty ports and userinfo are still visible.
        scheme, user, host, port, _registry, path, _opaque, query, fragment = URI::RFC3986_PARSER.split(url)
        return unless GIT_SCHEMES.include?(scheme) && url.start_with?("#{scheme}://")
        return if query || fragment
        return unless valid_git_authority?(scheme, user, host, port)

        # Older Nix prefixed a slash even for an absolute SCP-style SSH path.
        path = path.delete_prefix('/') if scheme == 'ssh' && path&.start_with?('//')
        return unless path&.start_with?('/') && path != '/' && !AMBIGUOUS_PATH.match?(path)
        return if scheme != 'file' && AMBIGUOUS_NETWORK_ESCAPE.match?(path)

        url
      rescue URI::Error
        nil
      end

      def valid_git_authority?(scheme, user, host, port)
        return host == '' && user.nil? && port.nil? if scheme == 'file'

        GIT_HOST.match?(host) && (port.nil? || port.to_i.between?(1, 65_535)) &&
          (user.nil? || (scheme == 'ssh' && SSH_USERNAME.match?(user)))
      end

      def validate_revision!(rev)
        return if rev.is_a?(String) && rev.ascii_only? && GitCompare::SHA.match?(rev)

        raise UnsupportedSource, 'Changed dependency lacks a full immutable Git revision'
      end
    end
  end
end
