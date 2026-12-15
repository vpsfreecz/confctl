# frozen_string_literal: true

require 'spec_helper'
require 'confctl/flake_lock'

RSpec.describe ConfCtl::FlakeLock do
  it 'reads root inputs and nested chained follows using the declared root node' do
    lock = described_class.new('flake.lock', {
      'version' => 7, 'root' => 'actual-root',
      'nodes' => {
        'actual-root' => { 'inputs' => { 'package' => 'arbitrary', 'os' => %w[package os], 'nixpkgs' => %w[os nixpkgs] } },
        'arbitrary' => { 'locked' => {}, 'inputs' => { 'os' => 'arbitrary-2' } },
        'arbitrary-2' => { 'locked' => {}, 'inputs' => { 'nixpkgs' => 'leaf-3' } },
        'leaf-3' => { 'locked' => { 'type' => 'github', 'owner' => 'NixOS', 'repo' => 'nixpkgs', 'rev' => 'a' * 40 } }
      }
    })
    expect(lock.root_inputs).to eq(%w[nixpkgs os package])
    expect(lock.input_info('nixpkgs')).to include(rev: 'a' * 40, url: 'https://github.com/NixOS/nixpkgs')
    expect(lock.input_info('package/os/nixpkgs')).to eq(lock.input_info('nixpkgs'))
  end

  it 'uses the locked Git URL ahead of original GitHub fields' do
    lock = described_class.new('flake.lock', {})
    original = { 'type' => 'github', 'owner' => 'NixOS', 'repo' => 'nixpkgs' }
    locked = { 'type' => 'git', 'url' => 'git+https://gitlab.example.test/team/nixpkgs.git' }
    expect(lock.node_info('locked' => locked, 'original' => original)).to include(url: 'https://gitlab.example.test/team/nixpkgs.git')
    locked.delete('url')
    expect(lock.node_info('locked' => locked, 'original' => original)).to include(url: 'https://github.com/NixOS/nixpkgs')
  end

  it 'resolves a Nix local Git URL to the clone spelling used by the guard' do
    lock = described_class.new('flake.lock', {})
    locked = { 'type' => 'git', 'url' => 'file:/srv/Repo%20name.git' }
    expect(lock.node_info('locked' => locked)).to include(url: 'file:///srv/Repo%20name.git')
    expect(locked['url']).to eq('file:/srv/Repo%20name.git')
  end
end
