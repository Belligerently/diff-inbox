# frozen_string_literal: true

require_relative "github"
require_relative "github_cli"
require_relative "store"
require_relative "demo"
require_relative "sign_in_dialog"
require_relative "window"

module PRManager
  class Application
    def initialize(demo:, cli: nil, browser: nil)
      @demo = demo
      @cli = cli || GitHubCLI.new unless demo
      @browser = browser || ->(url) { Gio::AppInfo.launch_default_for_uri(url, nil) }
    end

    def run
      Gtk.init
      @auth_workers = WorkerPool.new(size: 1) unless @demo
      launch_token = ENV["GITHUB_TOKEN"].to_s.strip unless @demo
      @token = launch_token unless launch_token.to_s.empty?
      open_window
      detect_github_session unless @demo || @token || !@cli.available?
      Gtk.main
    ensure
      @auth_workers&.close
      @reviews&.close
      @store&.close
    end

    private

    def open_window(account = nil, seed: [])
      scope = Store.scope(token: @token, demo: @demo, account_id: account&.id)
      new_store = Store.open(token: @token, demo: @demo, account_id: account&.id)
      new_reviews = ReviewStore.open(scope)
      if !seed.empty? && new_reviews.restore_repositories(new_store, default: nil).nil?
        new_reviews.repositories = seed
      end
      next_window = Window.new(source: source_for(account), store: new_store, reviews: new_reviews, demo: @demo,
                               auth_label: account ? "Reconnect GitHub · @#{account.login}" : "Sign in with GitHub",
                               auth_action: sign_in_action)
      next_window.show
      @window&.dispose
      @reviews&.close
      @store&.close
      @window, @store, @reviews = next_window, new_store, new_reviews
    rescue StandardError
      next_window&.dispose
      new_reviews&.close
      new_store&.close
      raise
    end

    def sign_in_action
      method(:sign_in) unless @demo || @token
    end

    def source_for(account)
      return Demo.new if @demo

      provider = -> { account_token(account) } if account
      GitHub.new(token: @token, token_provider: provider, viewer_login: account&.login)
    end

    def account_token(account)
      @cli.token_for(account)
    rescue GitHubCLI::Error => error
      raise GitHub::Error, error.message
    end

    def detect_github_session
      @window.authenticate_state("Checking GitHub…", enabled: false)
      @auth_workers.submit(-> { @cli.account }) do |account, _error|
        if account
          connect(account)
        else
          @window.authenticate_state("Sign in with GitHub", enabled: true)
        end
      end
    end

    def sign_in(parent)
      SignInDialog.new(cli: @cli, workers: @auth_workers, browser: @browser).show(parent) { |account| connect(account) }
    rescue GitHubCLI::Error => error
      @window.notify(error.message)
    end

    def connect(account)
      seed = @account.nil? ? @window.repository_selection : []
      open_window(account, seed: seed)
      @account = account
      @window.notify("Signed in as @#{account.login}.")
    rescue SQLite3::Exception, SystemCallError => error
      caption = @account ? "Reconnect GitHub · @#{@account.login}" : "Sign in with GitHub"
      @window.authenticate_state(caption, enabled: true)
      @window.notify("Could not open the GitHub workspace: #{error.message}")
    end
  end
end
