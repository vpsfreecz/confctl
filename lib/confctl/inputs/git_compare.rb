require 'confctl/git_repo_mirror'

module ConfCtl
  module Inputs
    class GitCompare
      class Error < StandardError; end

      SHA = GitRepoMirror::SHA

      def compare(url:, old_rev:, new_rev:)
        unless url.is_a?(String) && !url.empty? &&
               [old_rev, new_rev].all? { |value| value.is_a?(String) && SHA.match?(value) }
          raise Error, 'Git comparison requires a repository and full commit SHAs'
        end
        return :identical if old_rev == new_rev

        GitRepoMirror.new(url, quiet: true).compare(old_rev, new_rev)
      rescue GitRepoMirror::Error => e
        raise Error, e.message
      end
    end
  end
end
