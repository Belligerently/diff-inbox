# frozen_string_literal: true

require "json"
require "open3"
require "uri"

module PRManager
  class GitHubCLI
    HOST = "github.com"
    ENVIRONMENT = {
      "GH_TOKEN" => nil, "GITHUB_TOKEN" => nil, "GH_DEBUG" => nil, "GH_PROMPT_DISABLED" => "1", "NO_COLOR" => "1",
      "GH_NO_UPDATE_NOTIFIER" => "1"
    }.freeze
    LOGIN = /\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z/
    TOKEN = /\A[A-Za-z0-9_.-]{15,4096}\z/
    Account = Data.define(:id, :login)

    class Error < StandardError; end

    def self.executable(path: ENV.fetch("PATH", ""), home: Dir.home)
      directories = path.split(File::PATH_SEPARATOR) << File.join(home, ".local", "bin")
      directories.grep(%r{\A/}).each do |directory|
        candidate = File.join(directory, "gh")
        return candidate if File.file?(candidate) && File.executable?(candidate)
      end
      nil
    end

    def initialize(executable: self.class.executable, capture: Open3.method(:capture3))
      @executable = executable
      @capture = capture
      @credential_lock = Mutex.new
    end

    def available?
      !@executable.nil?
    end

    def account
      return unless available?

      stdout, _, status = @capture.call(ENVIRONMENT, @executable, "api", "--hostname", HOST, "user", "--jq", "{id, login}")
      return unless status.success?

      profile = JSON.parse(stdout)
      id, login = profile.values_at("id", "login") if profile.is_a?(Hash)
      Account.new(id, login.freeze) if id.is_a?(Integer) && id.positive? && login.is_a?(String) && LOGIN.match?(login)
    rescue JSON::ParserError, SystemCallError
      nil
    end

    def token_for(account)
      @credential_lock.synchronize do
        stdout, _, status = @capture.call(ENVIRONMENT, @executable, "auth", "token", "--hostname", HOST, "--user", account.login)
        token = stdout.strip
        return token if status.success? && TOKEN.match?(token)

        raise Error, "GitHub CLI could not provide your session. Reconnect to GitHub."
      end
    rescue SystemCallError
      raise Error, "GitHub CLI is unavailable. Reconnect after installing it."
    end

    def login
      raise Error, "Install GitHub CLI (github-cli on Void Linux) to sign in." unless available?

      Login.new(@executable)
    end

    class Login
      def initialize(executable)
        @executable = executable
        @lock = Mutex.new
        @cancelled = false
      end

      def run
        return if cancelled?

        result = nil
        Open3.popen2e(ENVIRONMENT, @executable, "auth", "login", "--web", "--hostname", HOST, "--skip-ssh-key") do |input, output, child|
          input.close
          @lock.synchronize do
            @child = child
            stop_child if @cancelled
          end
          output.each_line do |line|
            break if cancelled?

            code = line[/one-time code:\s*([A-Z0-9]{4}-[A-Z0-9]{4})\b/i, 1]
            yield(:code, code) if code
            line.scan(%r{https://[^\s<>]+}).each do |url|
              yield(:url, url) if allowed_url?(url)
            end
          end
          result = child.value
        end
        return if cancelled?

        raise Error, "GitHub sign-in did not complete. Try again." unless result&.success?

        true
      rescue SystemCallError, IOError
        return if cancelled?

        raise Error, "Could not run GitHub CLI."
      ensure
        @lock.synchronize { @child = nil }
      end

      def cancel
        @lock.synchronize do
          @cancelled = true
          stop_child
        end
      end

      private

      def allowed_url?(url)
        uri = URI.parse(url)
        uri.is_a?(URI::HTTPS) && uri.host == HOST && uri.port == 443 && uri.userinfo.nil? &&
          %w[/login/device /login/oauth/authorize].include?(uri.path)
      rescue URI::InvalidURIError
        false
      end

      def cancelled?
        @lock.synchronize { @cancelled }
      end

      def stop_child
        Process.kill("TERM", @child.pid) if @child&.alive?
      rescue Errno::ESRCH
        nil
      end
    end
  end
end
