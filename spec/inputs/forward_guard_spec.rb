require 'spec_helper'
require 'confctl/flake_lock'
require 'confctl/inputs/forward_guard'

RSpec.describe ConfCtl::Inputs::ForwardGuard do
  let(:provider) { instance_double(ConfCtl::Inputs::GitCompare) }
  let(:guard) { described_class.new(provider: provider) }

  def source(rev = 'a' * 40, repo = 'source')
    { 'locked' => { 'type' => 'github', 'owner' => 'example', 'repo' => repo, 'rev' => rev } }
  end

  def graph
    {
      'version' => 7,
      'root' => 'entry',
      'nodes' => {
        'entry' => { 'inputs' => { 'parent' => 'p', 'alias' => %w[parent leaf] } },
        'p' => source.merge('inputs' => { 'leaf' => 'l' }),
        'l' => source('b' * 40, 'dependency')
      }
    }
  end

  def compare(url: 'https://github.com/example/source', old_rev: 'a' * 40, new_rev: 'c' * 40, result: :ahead)
    expect(provider).to receive(:compare).with(url: url, old_rev: old_rev, new_rev: new_rev)
                                         .once.and_return(result)
  end

  it 'accepts identical revisions locally, including an ordinary FlakeLock object' do
    expect(provider).not_to receive(:compare)
    result = guard.validate(ConfCtl::FlakeLock.new('old', graph), graph)
    expect(result.status).to eq(:unchanged)
    expect(result).to be_success
    expect(result.changes).to be_empty
  end

  it 'ignores arbitrary generated node renumbering and input ordering' do
    candidate = graph
    candidate['nodes']['renumbered'] = candidate['nodes'].delete('l')
    candidate['nodes']['p']['inputs']['leaf'] = 'renumbered'
    expect(guard.validate(graph, candidate).status).to eq(:unchanged)
  end

  it 'accepts forward root revisions' do
    candidate = graph
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    compare
    result = guard.validate(graph, candidate)
    expect(result.status).to eq(:updated)
    expect(result.changes.map(&:path)).to eq(['parent'])
    expect(result.changes.first.old_rev).to eq('a' * 40)
  end

  it 'checks root aliases and reports their targets' do
    candidate = graph
    candidate['nodes']['l']['locked']['rev'] = 'c' * 40
    compare(url: 'https://github.com/example/dependency', old_rev: 'b' * 40)
    result = guard.validate(graph, candidate)
    expect(result.status).to eq(:updated)
    expect(result.changes.map(&:path)).to eq(['alias', 'parent/leaf'])
  end

  it 'allows a parent to drop unselected dependencies including their follows aliases' do
    baseline = graph
    baseline['nodes']['entry']['inputs'].delete('alias')
    baseline['nodes']['p']['inputs']['treefmt-nix'] = 'l'
    baseline['nodes']['p']['inputs']['formatter'] = %w[parent treefmt-nix]
    baseline['nodes']['l']['inputs'] = { 'nixpkgs' => 'pkgs' }
    baseline['nodes']['pkgs'] = source('b' * 40, 'nixpkgs')
    candidate = Marshal.load(Marshal.dump(baseline))
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    candidate['nodes']['p'].delete('inputs')
    compare
    result = guard.validate(baseline, candidate)
    expect(result).to be_success
    expect(result.changes.map(&:path)).to include('parent/treefmt-nix', 'parent/formatter/nixpkgs')
  end

  it 'ignores unselected source changes even when a root alias points to them' do
    candidate = graph
    candidate['nodes']['l']['locked'] = { 'type' => 'path', 'path' => '/new' }
    expect(provider).not_to receive(:compare)
    expect(guard.validate(graph, candidate, inputs: ['parent'])).to be_success
    expect(guard.validate(graph, candidate, inputs: ['alias'])).to be_error
  end

  it 'rejects an explicitly selected nested rollback even when its parent advances' do
    candidate = graph
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    candidate['nodes']['l']['locked']['rev'] = 'd' * 40
    compare
    compare(url: 'https://github.com/example/dependency', old_rev: 'b' * 40, new_rev: 'd' * 40, result: :behind)
    result = guard.validate(graph, candidate, inputs: %w[parent parent/leaf])
    expect(result).to be_rejected
    expect(result).not_to be_success
    expect(result.issues.join).to include('parent/leaf', 'behind', 'b' * 40, 'd' * 40)
  end

  %i[behind diverged].each do |outcome|
    it "rejects #{outcome} history despite newer candidate metadata" do
      candidate = graph
      candidate['nodes']['p']['locked'].merge!('rev' => 'c' * 40, 'lastModified' => 2_000_000_000)
      compare(result: outcome)
      expect(guard.validate(graph, candidate)).to be_rejected
    end
  end

  it 'accepts merge and later-revert commits when they contain the original commit' do
    candidate = graph
    candidate['nodes']['p']['locked'].merge!('rev' => 'c' * 40, 'lastModified' => 1, 'narHash' => 'sha256-new')
    compare
    expect(guard.validate(graph, candidate)).to be_success
  end

  %w[repo owner host type dir].each do |attribute|
    it "does not accept a changed #{attribute} as ordinary forward movement" do
      candidate = graph
      candidate['nodes']['p']['locked'].merge!(attribute => 'different', 'rev' => 'c' * 40)
      expect(provider).not_to receive(:compare)
      expect(guard.validate(graph, candidate)).not_to be_success
    end
  end

  it 'matches GitHub names case-insensitively while preserving the exact clone URL' do
    candidate = graph
    candidate['nodes']['p']['locked'].merge!('rev' => 'c' * 40, 'owner' => 'EXAMPLE', 'repo' => 'SOURCE')
    compare(url: 'https://github.com/EXAMPLE/SOURCE')
    expect(guard.validate(graph, candidate)).to be_success
  end

  ['.', '..', 'name/other', 'name?key=value', nil].each do |name|
    it "rejects invalid GitHub repository component #{name.inspect}" do
      candidate = graph
      candidate['nodes']['p']['locked']['owner'] = name
      expect(provider).not_to receive(:compare)
      expect(guard.validate(graph, candidate)).to be_error
    end
  end

  context 'with a generic Git dependency' do
    let(:url) { 'https://gitlab.example.test:8443/group/subgroup/Project.git' }
    let(:old) do
      graph.tap do |data|
        data['nodes']['l'].merge!(
          'flake' => false,
          'locked' => {
            'type' => 'git', 'url' => url, 'ref' => 'refs/heads/main',
            'rev' => 'b' * 40, 'dir' => 'package', 'submodules' => true,
            'lfs' => false, 'exportIgnore' => false, 'shallow' => false, 'allRefs' => true,
            'revCount' => 120, 'narHash' => 'sha256-old', 'lastModified' => 1_750_000_000
          },
          'original' => { 'type' => 'git', 'url' => url, 'ref' => 'refs/heads/main' }
        )
      end
    end
    let(:candidate) { Marshal.load(Marshal.dump(old)) }
    let(:locked) { candidate.dig('nodes', 'l', 'locked') }

    it 'allows revision-dependent metadata to advance and shares evidence across follows aliases' do
      locked.merge!('rev' => 'c' * 40, 'revCount' => 121, 'narHash' => 'sha256-new', 'lastModified' => 1_750_001_000)
      compare(url: url, old_rev: 'b' * 40)
      result = guard.validate(old, candidate)
      expect(result.status).to eq(:updated)
      expect(result.changes.map(&:path)).to eq(['alias', 'parent/leaf'])
    end

    {
      'git+https://[2001:db8::1]:8443/group/Project.git' => 'https://[2001:db8::1]:8443/group/Project.git',
      'git+http://git.example.test:8080/Repo.git' => 'http://git.example.test:8080/Repo.git',
      'ssh://git-user@private_git:2222/~/Repo.git' => 'ssh://git-user@private_git:2222/~/Repo.git',
      'git+ssh://git@example.test//srv/Repo.git' => 'ssh://git@example.test//srv/Repo.git',
      'git://git.example.test:9418/Repo.git' => 'git://git.example.test:9418/Repo.git',
      'ftp://git.example.test/Repo.git' => 'ftp://git.example.test/Repo.git',
      'git+ftps://git.example.test/Repo.git' => 'ftps://git.example.test/Repo.git',
      'git+file:///srv/Repo%20%25name.git' => 'file:///srv/Repo%20%25name.git',
      'file:/srv/Repo.git' => 'file:///srv/Repo.git'
    }.each do |locator, clone_url|
      it "uses #{clone_url} as the mirror URL for #{locator}" do
        old['nodes']['l']['locked']['url'] = locator
        locked['rev'] = 'c' * 40
        compare(url: clone_url, old_rev: 'b' * 40)
        expect(guard.validate(old, candidate)).to be_success
      end
    end

    {
      'url' => 'https://gitlab.example.test:8443/group/subgroup/Other.git',
      'ref' => 'refs/heads/release',
      'dir' => 'other',
      'submodules' => false,
      'lfs' => true,
      'exportIgnore' => true,
      'shallow' => true,
      'allRefs' => false,
      'verifyCommit' => true,
      'publicKey' => 'fixture-key'
    }.each do |key, value|
      it "rejects a changed #{key} without requesting evidence" do
        locked.merge!('rev' => 'c' * 40, key => value)
        expect(provider).not_to receive(:compare)
        expect(guard.validate(old, candidate).rejections.map(&:kind).uniq).to eq([:source_changed])
      end
    end

    it 'rejects switching fetcher types even when they resolve to the same repository' do
      old['nodes']['l']['locked'] = source('b' * 40, 'dependency').fetch('locked')
      locked.replace('type' => 'git', 'url' => 'https://github.com/example/dependency', 'rev' => 'c' * 40)
      expect(provider).not_to receive(:compare)
      expect(guard.validate(old, candidate).rejections.map(&:kind).uniq).to eq([:source_changed])
    end

    it 'requires the locked transport and SSH username to stay stable' do
      old['nodes']['l']['locked']['url'] = 'ssh://git@example.test/Repo.git'
      expect(provider).not_to receive(:compare)
      %w[https://example.test/Repo.git ssh://other@example.test/Repo.git].each do |changed_url|
        locked.merge!('url' => changed_url, 'rev' => 'c' * 40)
        expect(guard.validate(old, candidate).rejections.map(&:kind).uniq).to eq([:source_changed])
      end
    end

    it 'keeps the raw locked identity when a URL has equivalent Git spellings' do
      old['nodes']['l']['locked']['url'] = 'file:/srv/Repo.git'
      locked.merge!('url' => 'file:///srv/Repo.git', 'rev' => 'c' * 40)
      expect(provider).not_to receive(:compare)
      expect(guard.validate(old, candidate).rejections.map(&:kind).uniq).to eq([:source_changed])
    end

    it 'shares ancestry evidence when distinct supported fetchers use the exact same URL and revisions' do
      old['nodes']['l']['locked'].merge!('url' => 'https://github.com/example/source', 'rev' => 'a' * 40)
      candidate['nodes']['p']['locked']['rev'] = 'c' * 40
      locked['rev'] = 'c' * 40
      compare
      expect(guard.validate(old, candidate).changes.map(&:path)).to eq(['alias', 'parent', 'parent/leaf'])
    end

    { 'revCount' => 121, 'narHash' => 'sha256-new', 'lastModified' => 1_750_001_000 }.each do |key, value|
      it "rejects altered #{key} when the Git revision is unchanged" do
        locked[key] = value
        expect(provider).not_to receive(:compare)
        expect(guard.validate(old, candidate).rejections.map(&:kind).uniq).to eq([:revision_metadata_changed])
      end
    end

    it 'flags an integer attribute changed to an equivalent float at the same revision' do
      locked['revCount'] = locked['revCount'].to_f
      expect(provider).not_to receive(:compare)
      expect(guard.validate(old, candidate)).to be_error
    end

    {
      'credentials' => 'https://user:fixture-secret@gitlab.example.test/group/repo.git',
      'empty user info' => 'https://@gitlab.example.test/group/repo.git',
      'empty port' => 'https://gitlab.example.test:/group/repo.git',
      'invalid port' => 'ssh://git.example.test:65536/group/repo.git',
      'query' => 'https://gitlab.example.test/group/repo.git?token=fixture-secret',
      'fragment' => 'https://gitlab.example.test/group/repo.git#fixture-secret',
      'remote-helper syntax' => 'https::fixture-secret',
      'arbitrary transport' => 'ext://fixture-secret',
      'SCP syntax in a lock' => 'git@gitlab.example.test:/group/repo.git',
      'SSH password' => 'ssh://git:fixture-secret@gitlab.example.test/group/repo.git',
      'option-like SSH username' => 'ssh://-abc@gitlab.example.test/group/repo.git',
      'encoded SSH username separator' => 'ssh://git%40user@gitlab.example.test/group/repo.git',
      'option-like SSH hostname' => 'ssh://-fixture-secret/group/repo.git',
      'missing host' => 'git:///group/repo.git',
      'missing repository path' => 'https://gitlab.example.test/',
      'unsupported file authority' => 'file://fixture-secret/group/repo.git',
      'relative file path' => 'file:group/repo.git',
      'relative bare path' => './group/repo.git',
      'option-like locator' => '--upload-pack=fixture-secret',
      'encoded control character' => 'file:///group/Repo%00.git',
      'encoded slash' => 'https://gitlab.example.test/group%2Frepo.git',
      'dot segments' => 'https://gitlab.example.test/group/%2e./repo.git',
      'malformed escape' => 'https://gitlab.example.test/group/%wo.git'
    }.each do |shape, value|
      it "reports #{shape} as missing evidence without echoing the locator or fetching" do
        locked.merge!('rev' => 'c' * 40, 'url' => value)
        expect(provider).not_to receive(:compare)
        result = guard.validate(old, candidate)
        expect(result).to be_error
        expect(result.issues.join).not_to include(value, 'fixture-secret')
      end
    end

    { 'rev' => 'main', 'ref' => 100, 'revCount' => -1, 'lfs' => 'false', 'unknown' => 'fixture-value' }.each do |key, value|
      it "fails closed for malformed or unrecognized #{key}" do
        locked.merge!('rev' => 'c' * 40, key => value)
        expect(provider).not_to receive(:compare)
        expect(guard.validate(old, candidate)).to be_error
      end
    end

    it 'accepts an immutable addition without cloning it' do
      baseline = graph
      baseline['nodes']['p']['inputs'].delete('leaf')
      baseline['nodes']['entry']['inputs'].delete('alias')
      expect(provider).not_to receive(:compare)
      expect(guard.validate(baseline, candidate)).to be_success
    end
  end

  %w[narHash lastModified dir].each do |attribute|
    it "rejects changed #{attribute} at an equal revision" do
      candidate = graph
      candidate['nodes']['p']['locked'][attribute] = attribute == 'lastModified' ? 100 : 'changed'
      expect(provider).not_to receive(:compare)
      expect(guard.validate(graph, candidate)).to be_rejected
    end
  end

  it 'rejects switching between a flake and raw source' do
    candidate = graph
    candidate['nodes']['p']['flake'] = false
    expect(guard.validate(graph, candidate)).to be_rejected
  end

  it 'permits revision updates to raw GitHub sources' do
    old = graph
    old['nodes']['l']['flake'] = false
    candidate = Marshal.load(Marshal.dump(old))
    candidate['nodes']['l']['locked']['rev'] = 'c' * 40
    compare(url: 'https://github.com/example/dependency', old_rev: 'b' * 40)
    expect(guard.validate(old, candidate)).to be_success
  end

  it 'rejects removed logical paths even when they were aliases' do
    candidate = graph
    candidate['nodes']['entry']['inputs'].delete('alias')
    result = guard.validate(graph, candidate)
    expect(result).to be_rejected
    expect(result.issues.join).to include('alias', 'removed')
  end

  it 'accepts new supported immutable dependencies and reports them' do
    candidate = graph
    candidate['nodes']['entry']['inputs']['new'] = 'n'
    candidate['nodes']['n'] = source
    result = guard.validate(graph, candidate)
    expect(result.status).to eq(:updated)
    expect(result.changes.map(&:path)).to eq(['new'])
    expect(result.changes.first.old_node).to be_nil
  end

  it 'retains unchanged unsupported path sources without giving changed sources a bypass' do
    old = graph
    old['nodes']['l']['locked'] = { 'type' => 'path', 'path' => '/source' }
    expect(guard.validate(old, old).status).to eq(:unchanged)
    candidate = Marshal.load(Marshal.dump(old))
    candidate['nodes']['l']['locked']['path'] = '/changed'
    expect(guard.validate(old, candidate)).to be_error
  end

  it 'fails closed for unsupported new dependencies' do
    candidate = graph
    candidate['nodes']['entry']['inputs']['new'] = 'n'
    candidate['nodes']['n'] = { 'locked' => { 'type' => 'tarball', 'url' => 'https://example.com/archive' } }
    expect(guard.validate(graph, candidate)).to be_error
  end

  [nil, 'short', 'main'].each do |rev|
    it "fails closed for nonimmutable revision #{rev.inspect}" do
      candidate = graph
      candidate['nodes']['p']['locked']['rev'] = rev
      expect(guard.validate(graph, candidate)).to be_error
    end
  end

  it 'fails closed for unknown extraction attributes without exposing their values' do
    candidate = graph
    candidate['nodes']['p']['locked']['privateToken'] = 'secret-value'
    result = guard.validate(graph, candidate)
    expect(result).to be_error
    expect(result.issues.join).not_to include('secret-value')
  end

  it 'reports unavailable provider evidence as an error even alongside a known rejection' do
    candidate = graph
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    candidate['nodes']['l']['locked']['rev'] = 'd' * 40
    allow(provider).to receive(:compare).and_raise(ConfCtl::Inputs::GitCompare::Error, 'Unavailable evidence')
    compare(result: :behind)
    expect(guard.validate(graph, candidate)).to be_error
  end

  it 'fails closed for unexpected provider outcomes' do
    candidate = graph
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    compare(result: nil)
    expect(guard.validate(graph, candidate)).to be_error
  end

  it 'deduplicates failed evidence requests shared by aliases' do
    candidate = graph
    candidate['nodes']['l']['locked']['rev'] = 'c' * 40
    expect(provider).to receive(:compare).once.and_raise(ConfCtl::Inputs::GitCompare::Error, 'Unavailable evidence')
    result = guard.validate(graph, candidate, inputs: %w[alias parent/leaf])
    expect(result).to be_error
    expect(result.issues.size).to eq(2)
  end

  it 'does not reuse comparison evidence for another revision pair or validation run' do
    candidate = graph
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    expect(provider).to receive(:compare).twice.and_return(:ahead)
    2.times { expect(guard.validate(graph, candidate)).to be_success }
  end

  it 'returns typed graph errors rather than accepting unsupported lock versions' do
    candidate = graph
    candidate['version'] = 100
    expect(guard.validate(graph, candidate)).to be_error
  end

  it 'reports structured behind rejections without treating them as validator success' do
    candidate = graph
    candidate['nodes']['l']['locked']['rev'] = 'c' * 40
    compare(url: 'https://github.com/example/dependency', old_rev: 'b' * 40, result: :behind)
    result = guard.validate(graph, candidate)
    expect(result).to be_behind_only
    expect(result).not_to be_success
    expect(result.rejections.map { |r| [r.kind, r.path, r.old_rev, r.new_rev] }).to eq([
                                                                                         [:behind, 'alias', 'b' * 40, 'c' * 40]
                                                                                       ])
  end

  it 'never classifies mixed policy failures as behind-only' do
    candidate = graph
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    candidate['nodes']['l']['locked']['narHash'] = 'changed'
    compare(result: :behind)
    result = guard.validate(graph, candidate)
    expect(result).not_to be_behind_only
    expect(result.rejections.map(&:kind).uniq).to contain_exactly(:behind, :revision_metadata_changed)
  end

  it 'keeps evidence errors fatal even when every known rejection is behind' do
    candidate = graph
    candidate['nodes']['p']['locked']['rev'] = 'c' * 40
    candidate['nodes']['l']['locked']['rev'] = 'd' * 40
    compare(result: :behind)
    allow(provider).to receive(:compare).with(hash_including(url: 'https://github.com/example/dependency')).and_raise(ConfCtl::Inputs::GitCompare::Error, 'unknown')
    result = guard.validate(graph, candidate)
    expect(result).to be_error
    expect(result).not_to be_behind_only
  end

  it 'classifies removed paths and source changes without parsing diagnostics' do
    candidate = graph
    candidate['nodes']['entry']['inputs'].delete('alias')
    candidate['nodes']['p']['locked']['dir'] = 'subdir'
    result = guard.validate(graph, candidate)
    expect(result.rejections.map(&:kind)).to contain_exactly(:removed, :source_changed)
    expect(result).not_to be_behind_only
  end
end
