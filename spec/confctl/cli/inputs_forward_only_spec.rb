# frozen_string_literal: true

require 'spec_helper'
require 'confctl'
require 'confctl/cli'
require 'tmpdir'

RSpec.describe 'forward-only input CLI' do
  include CliHelper

  let(:options) { { commit: false, changelog: false, downgrade: true, editor: false, 'forward-only': true } }
  let(:response) { { status: :unchanged, changed: false, changes: [], issues: [] } }
  let(:lock) { instance_double(ConfCtl::FlakeLock, input_info: { short_rev: 'aaaaaaaa' }) }

  before do
    allow(ConfCtl::ConfDir).to receive(:path).and_return('/conf')
    allow(ConfCtl::ConfDir).to receive(:require_flake!)
    allow(ConfCtl::Inputs::Updater).to receive(:run!).and_return(response)
    allow(ConfCtl::FlakeLock).to receive(:load).and_return(lock)
  end

  it 'passes the root guard option without making downgrade an override' do
    command = ConfCtl::Cli::Inputs::Root.new({ color: 'never' }, options, ['source'])
    expect { command.update }.to output("No changes.\n").to_stdout
    expect(ConfCtl::Inputs::Updater).to have_received(:run!).with(hash_including(forward_only: true, downgrade: true))
  end

  it 'passes the channel guard option after selecting and deduplicating targets' do
    command = ConfCtl::Cli::Inputs::Channels.new({ color: 'never' }, options, ['{a,b}', 'nixpkgs'])
    allow(command).to receive(:eval_channels).and_return('a' => { 'nixpkgs' => 'source' }, 'b' => { 'nixpkgs' => 'source' })
    expect { command.update }.to output("Input update for channels a, b/nixpkgs:\nNo changes.\n").to_stdout
    expect(ConfCtl::Inputs::Updater).to have_received(:run!).with(hash_including(forward_only: true, inputs: ['source']))
  end

  it 'passes the machine guard option' do
    command = ConfCtl::Cli::Inputs::Machines.new({ color: 'never' }, options, %w[host nixpkgs])
    nix = instance_double(ConfCtl::Nix)
    allow(ConfCtl::Nix).to receive(:new).and_return(nix)
    allow(nix).to receive(:eval_inputs_info).with('host').and_return('nixpkgs' => { 'input' => 'source' })
    expect { command.update }.to output("Input update for host/nixpkgs:\nNo changes.\n").to_stdout
    expect(ConfCtl::Inputs::Updater).to have_received(:run!).with(hash_including(forward_only: true, inputs: ['source']))
  end

  it 'reports all skipped attempts and retained revisions without claiming an update' do
    rejection = ConfCtl::Inputs::ForwardGuard::Rejection.new(kind: :behind, path: 'source/nested', old_rev: 'a' * 40, new_rev: 'b' * 40)
    response[:skipped] = [{ input: 'source', requested_inputs: %w[alias source], rejections: [rejection] }]
    command = ConfCtl::Cli::Inputs::Root.new({ color: 'never' }, options, ['source'])
    expect { command.update }.to output("Skipped update for alias, source (source): upstream is behind.\n  source/nested: retaining #{'a' * 40}; candidate #{'b' * 40}\nNo changes.\n").to_stdout
  end

  it 'keeps check-update strict for a supplied behind artifact' do
    old_lock = {
      'version' => 7, 'root' => 'root', 'nodes' => {
        'root' => { 'inputs' => { 'source' => 'source' } },
        'source' => { 'locked' => { 'type' => 'github', 'owner' => 'example', 'repo' => 'source', 'rev' => 'a' * 40 } }
      }
    }
    new_lock = Marshal.load(Marshal.dump(old_lock))
    new_lock['nodes']['source']['locked']['rev'] = 'b' * 40
    allow(ConfCtl::FlakeLock).to receive(:load).with('old').and_return(old_lock)
    allow(ConfCtl::FlakeLock).to receive(:load).with('new').and_return(new_lock)
    provider = instance_double(ConfCtl::Inputs::GitCompare, compare: :behind)
    allow(ConfCtl::Inputs::GitCompare).to receive(:new).and_return(provider)
    command = ConfCtl::Cli::Inputs::Root.new({ color: 'never' }, { 'old-lock' => 'old', 'new-lock' => 'new' }, [])
    expect { command.check_update }.to raise_error(GLI::CustomExit) { |e| expect(e.exit_code).to eq(3) }
  end

  it 'propagates a known rejection as exit 3 without printing success' do
    response.merge!(status: :rejected, issues: ['source is behind'])
    command = ConfCtl::Cli::Inputs::Root.new({ color: 'never' }, options, ['source'])
    expect { command.update }.to raise_error(GLI::CustomExit) { |e| expect(e.exit_code).to eq(3) }
  end

  it 'propagates unknown evidence as an error without printing success' do
    response.merge!(status: :error, issues: ['Git ancestry unavailable'])
    command = ConfCtl::Cli::Inputs::Root.new({ color: 'never' }, options, ['source'])
    expect { command.update }.to raise_error(ConfCtl::Error, /Git ancestry unavailable/)
  end

  [%w[inputs update], %w[inputs channel update], %w[inputs machine update]].each do |command|
    it "advertises --forward-only for #{command.join(' ')}" do
      Dir.mktmpdir('confctl-guard-cli-') do |dir|
        res = run_confctl(*command, '--help', chdir: dir)
        expect(res.success?).to be(true), res.err
        expect(res.out).to include('--[no-]forward-only')
      end
    end
  end
end

RSpec.describe 'check-update CLI statuses' do
  include CliHelper

  let(:old_lock) do
    {
      'version' => 7, 'root' => 'entry',
      'nodes' => {
        'entry' => { 'inputs' => { 'source' => 'source' } },
        'source' => { 'locked' => { 'type' => 'path', 'path' => '/unchanged/source', 'narHash' => 'sha256-old' } }
      }
    }
  end

  def check_locks(candidate, *inputs)
    Dir.mktmpdir('confctl-check-update-') do |dir|
      old_path = File.join(dir, 'old.lock')
      new_path = File.join(dir, 'new.lock')
      File.write(old_path, JSON.generate(old_lock))
      File.write(new_path, JSON.generate(candidate))
      old_bytes = File.binread(old_path)
      new_bytes = File.binread(new_path)
      res = run_confctl('inputs', 'check-update', '--old-lock', old_path, '--new-lock', new_path, *inputs, chdir: dir)
      expect(File.binread(old_path)).to eq(old_bytes)
      expect(File.binread(new_path)).to eq(new_bytes)
      yield res
    end
  end

  it 'accepts an unchanged lock without requiring a confctl configuration' do
    check_locks(old_lock) do |res|
      expect(res.status.exitstatus).to eq(0), res.err
      expect(res.out).to include('No changes.')
    end
  end

  it 'checks only named inputs and rejects an unknown selection' do
    old_lock['nodes']['source']['inputs'] = { 'leaf' => 'leaf' }
    old_lock['nodes']['leaf'] = { 'locked' => { 'type' => 'path', 'path' => '/leaf' } }
    candidate = Marshal.load(Marshal.dump(old_lock))
    candidate['nodes']['source'].delete('inputs')
    check_locks(candidate, 'source') { |res| expect(res.status.exitstatus).to eq(0), res.err }
    check_locks(candidate, 'source/leaf') { |res| expect(res.status.exitstatus).to eq(3), res.err }
    check_locks(candidate, 'missing') { |res| expect(res.status.exitstatus).to eq(1), res.err }
  end

  it 'returns 3 when a previously reachable dependency is removed' do
    candidate = Marshal.load(Marshal.dump(old_lock))
    candidate['nodes']['entry']['inputs'] = {}
    check_locks(candidate) do |res|
      expect(res.status.exitstatus).to eq(3), res.err
      expect(res.err).to include('previously reachable dependency was removed')
    end
  end

  it 'returns 1 for a changed unsupported source' do
    candidate = Marshal.load(Marshal.dump(old_lock))
    candidate['nodes']['source']['locked']['narHash'] = 'sha256-new'
    check_locks(candidate) do |res|
      expect(res.status.exitstatus).to eq(1), res.err
      expect(res.err).to include('could not be verified')
    end
  end

  it 'returns 1 for an invalid graph' do
    check_locks({}) do |res|
      expect(res.status.exitstatus).to eq(1), res.err
      expect(res.err).to include('version-7')
    end
  end

  it 'checks real Git ancestry for Nix-generated absolute file locks' do
    Dir.mktmpdir('confctl-check-file-git-') do |dir|
      repo = File.join(dir, 'source repo')
      conf = File.join(dir, 'conf')
      FileUtils.mkdir_p([repo, conf])
      init_git_repo(repo)

      file_url = "file:#{dir}/source%20repo"
      File.write(File.join(conf, 'flake.nix'), <<~NIX)
        {
          inputs.source = { type = "git"; url = "#{file_url}"; flake = false; };
          outputs = { self, ... }: {};
        }
      NIX

      lock_path = File.join(conf, 'flake.lock')
      paths = %w[old.lock new.lock].map do |name|
        File.write(File.join(repo, 'data'), name)
        git_commit_all(repo, "fixture: #{name}")
        result = run_cmd('nix', '--extra-experimental-features', 'nix-command flakes', 'flake', 'lock', "path:#{conf}", chdir: conf)
        expect(result.success?).to be(true), result.err
        expect(JSON.parse(File.read(lock_path)).dig('nodes', 'source', 'locked')).to include('url' => file_url, 'type' => 'git')
        File.join(conf, name).tap { |path| File.rename(lock_path, path) }
      end
      original_bytes = paths.map { |path| File.binread(path) }
      cache = File.join(dir, 'cache')

      [paths, paths.reverse].zip([0, 3]).each do |(from, to), status|
        result = run_confctl(
          'inputs', 'check-update', '--old-lock', from, '--new-lock', to,
          chdir: conf, env: { 'XDG_CACHE_HOME' => cache }
        )
        expect(result.status.exitstatus).to eq(status), result.err
      end
      expect(paths.map { |path| File.binread(path) }).to eq(original_bytes)
    end
  end
end

RSpec.describe 'guarded channel update compatibility' do
  include CliHelper

  it 'works with old-style settings and channels without moduleOptions' do
    Dir.mktmpdir('confctl-legacy-channels-') do |dir|
      init_git_repo(dir)
      FileUtils.mkdir_p(File.join(dir, 'source'))
      File.write(File.join(dir, 'source', 'flake.nix'), '{ outputs = { ... }: {}; }')
      File.write(File.join(dir, 'flake.nix'), <<~NIX)
        {
          inputs.source.url = "path:./source";
          outputs = { ... }: {
            confctl.settings.nix.maxJobs = "auto";
            confctl.channels.legacy.nixpkgs = "source";
          };
        }
      NIX
      git_commit_all(dir, 'fixture: legacy channels')
      initial = run_cmd('nix', '--extra-experimental-features', 'nix-command flakes', 'flake', 'lock', chdir: dir)
      expect(initial.success?).to be(true), initial.err
      git_commit_all(dir, 'fixture: initial lock')
      original = File.binread(File.join(dir, 'flake.lock'))
      res = run_confctl('inputs', 'channel', 'update', '--forward-only', 'legacy', 'nixpkgs', chdir: dir)
      expect(res.success?).to be(true), "#{res.out}\n#{res.err}"
      expect(res.out).to include('Input update for channels legacy/nixpkgs:', 'No changes.')
      expect(File.binread(File.join(dir, 'flake.lock'))).to eq(original)
    end
  end
end

RSpec.describe 'input listing JSON' do
  include CliHelper

  it 'exposes full follows-resolved revisions and preserves the default table' do
    Dir.mktmpdir('confctl-input-json-') do |dir|
      File.write(File.join(dir, 'flake.nix'), '{ outputs = { ... }: {}; }')
      data = {
        'version' => 7, 'root' => 'entry',
        'nodes' => {
          'entry' => { 'inputs' => { 'parent' => 'parent', 'nixpkgs' => %w[parent leaf], 'path' => 'path' } },
          'parent' => { 'locked' => {}, 'inputs' => { 'leaf' => 'renumbered' } },
          'renumbered' => { 'locked' => { 'type' => 'github', 'owner' => 'NixOS', 'repo' => 'nixpkgs', 'rev' => 'a' * 40 } },
          'path' => { 'locked' => { 'type' => 'path', 'path' => '/example' } }
        }
      }
      File.write(File.join(dir, 'flake.lock'), JSON.generate(data))
      res = run_confctl('inputs', 'ls', '--json', 'nixpkgs', chdir: dir)
      expect(res.success?).to be(true), res.err
      expected = [
        { 'input' => 'nixpkgs', 'type' => 'github', 'ref' => nil, 'rev' => 'a' * 40, 'url' => 'https://github.com/NixOS/nixpkgs' }
      ]
      expect(JSON.parse(res.out)).to eq(expected)
      table = run_confctl('inputs', 'ls', 'nixpkgs', chdir: dir)
      expect(table.success?).to be(true), table.err
      expect(table.out).to include('aaaaaaaa')
      expect(table.out).not_to include('a' * 40)
      absent = run_confctl('inputs', 'ls', '--json', 'path', chdir: dir)
      expect(absent.success?).to be(true), absent.err
      expect(JSON.parse(absent.out).first).to include('input' => 'path', 'rev' => nil)
      unmatched = run_confctl('inputs', 'ls', '--json', 'missing', chdir: dir)
      expect(unmatched.success?).to be(true), unmatched.err
      expect(JSON.parse(unmatched.out)).to eq([])
    end
  end
end
