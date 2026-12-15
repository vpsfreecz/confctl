module ConfCtl
  module Inputs
    module NixOutputGuard
      GITHUB_API_CACHE_FALLBACK =
        %r{unable to download 'https://api\.github\.com/.*using cached version}m
      GITHUB_RATE_LIMIT = /rate limit exceeded/i
      GIT_CACHE_FALLBACK = Regexp.union(
        /could not update local clone of Git repository '[^\r\n]*'; continuing with the most recent version/,
        /could not get HEAD ref for repository '[^\r\n]*'; using expired cached ref '/
      )

      def self.check!(result, guarded: false)
        output = [result&.stdout, result&.stderr].compact.join("\n")
        if github_api_cache_fallback?(output)
          reject_github_cache!(output)
        elsif guarded && output.match?(GIT_CACHE_FALLBACK)
          raise ConfCtl::Error, 'Nix could not refresh a Git input and used a cached ref. Retry when the repository is reachable.'
        end
      end

      def self.reject_github_cache!(output)
        if github_rate_limit?(output)
          raise ConfCtl::Error, <<~MSG.strip
            Nix could not refresh GitHub input metadata because the GitHub API rate limit was exceeded.
            It used a cached version instead, so the selected input may not be the latest revision.
            Configure a GitHub token in Nix access-tokens or retry later.
          MSG
        end

        raise ConfCtl::Error, <<~MSG.strip
          Nix could not refresh GitHub input metadata and used a cached version instead.
          The selected input may not be the latest revision; retry after the GitHub API is reachable.
        MSG
      end

      def self.github_api_cache_fallback?(output)
        output.match?(GITHUB_API_CACHE_FALLBACK)
      end

      def self.github_rate_limit?(output)
        output.match?(GITHUB_RATE_LIMIT)
      end

      private_class_method :reject_github_cache!, :github_api_cache_fallback?, :github_rate_limit?
    end
  end
end
