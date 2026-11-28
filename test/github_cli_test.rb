# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "fileutils"
require "timeout"
require "tmpdir"
require_relative "../lib/pr_manager/github"
require_relative "../lib/pr_manager/github_cli"
require_relative "../lib/pr_manager/store"

class GitHubCLITest < Minitest::Test
  def test_finds_user_installed_cli_when_desktop_path_omits_it
    Dir.mktmpdir do |home|
      desktop_bin = File.join(home, "desktop-bin")
      user_bin = File.join(home, ".local", "bin")
      FileUtils.mkdir_p([desktop_bin, user_bin])
      user_cli = File.join(user_bin, "gh")
      desktop_cli = File.join(desktop_bin, "gh")
      File.write(user_cli, "", perm: 0o700)

      assert_equal user_cli, PRManager::GitHubCLI.executable(path: desktop_bin, home: home)

      File.write(desktop_cli, "", perm: 0o700)

      assert_equal desktop_cli, PRManager::GitHubCLI.executable(path: desktop_bin, home: home)
    end
  end

  def test_looks_up_account_and_pins_token_lookup_to_that_user
    calls = []
    stdout = ["{\"id\":123,\"login\":\"octocat\"}", "gho_AAAAAAAAAAAAAAAAAAAA\n"]
    helper = PRManager::GitHubCLI.new(executable: "/bin/gh", capture: lambda do |*command|
      calls << command
      [stdout.shift, "", Struct.new(:success?).new(true)]
    end)

    account = helper.account
    assert_equal 123, account.id
    assert_equal "octocat", account.login
    assert_equal "gho_AAAAAAAAAAAAAAAAAAAA", helper.token_for(account)
    assert_equal ["api", "--hostname", "github.com", "user", "--jq", "{id, login}"], calls[0].drop(2)
    assert_equal ["auth", "token", "--hostname", "github.com", "--user", "octocat"], calls[1].drop(2)
    assert_nil calls[0].first.fetch("GH_TOKEN")
    assert_nil calls[0].first.fetch("GITHUB_TOKEN")
  end

  def test_session_errors_do_not_disclose_cli_output
    helper = PRManager::GitHubCLI.new(executable: "/bin/gh", capture: lambda do |*|
      ["", "unexpected private stderr", Struct.new(:success?).new(false)]
    end)

    assert_nil helper.account
    error = assert_raises(PRManager::GitHubCLI::Error) do
      helper.token_for(PRManager::GitHubCLI::Account.new(4, "octocat"))
    end
    refute_includes error.message, "unexpected private stderr"
  end

  def test_parses_only_approved_github_urls_and_cancels_the_helper
    Dir.mktmpdir do |directory|
      path = File.join(directory, "gh")
      File.write(path, <<~SHELL)
        #!/bin/sh
        printf '%s\n' 'First copy your one-time code: ABCD-EFGH'
        printf '%s\n' 'Open this URL to continue: https://example.org/login/device'
        printf '%s\n' 'Open this URL to continue: https://github.com/login/device'
        exec sleep 25
      SHELL
      File.chmod(0o700, path)
      login = PRManager::GitHubCLI.new(executable: path).login
      events = []
      result = Timeout.timeout(4) do
        login.run do |kind, value|
          events << [kind, value]
          login.cancel if kind == :url
        end
      end
      assert_nil result
      assert_equal [[:code, "ABCD-EFGH"], [:url, "https://github.com/login/device"]], events
    end
  end

  def test_github_reuses_a_connection_and_obtains_a_current_token_for_each_request
    observed = []
    token = 0
    client = PRManager::GitHub.new(token_provider: -> { "token-#{token += 1}" })
    http = Object.new
    http.singleton_class.attr_accessor(:max_retries)
    http.define_singleton_method(:started?) { true }
    closed = 0
    http.define_singleton_method(:finish) { closed += 1 }
    http.define_singleton_method(:request) do |request|
      observed << request["Authorization"]
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response.body = "[]"
      response.instance_variable_set(:@read, true)
      response
    end
    connects = 0
    connect = lambda do |host, port, **options|
      assert_equal ["api.github.com", 443], [host, port]
      assert_equal true, options[:use_ssl]
      connects += 1
      http
    end
    Net::HTTP.stub(:start, connect) do
      client.pulls("org/repo")
      client.pulls("org/repo")
    end
    assert_equal ["Bearer token-1", "Bearer token-2"], observed
    assert_equal 1, connects
    client.close
    assert_equal 1, closed
  end

  def test_account_storage_stays_stable_when_a_token_rotates
    first = PRManager::Store.scope(token: "first", demo: false, account_id: 42)
    assert_equal first, PRManager::Store.scope(token: "second", demo: false, account_id: 42)
    refute_equal first, PRManager::Store.scope(token: "first", demo: false, account_id: 43)
    refute_equal first, PRManager::Store.scope(token: "first", demo: false)
    assert_equal "demo", PRManager::Store.scope(token: "first", demo: true, account_id: 42)
  end
end
