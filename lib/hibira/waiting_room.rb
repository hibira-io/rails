# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "openssl"
require "rack"
require "active_support/concern"

module Hibira
  # Waiting rooms: send visitors to the Hibira queue, let them in with a pass.
  #
  # In a controller:
  #
  #   class DropsController < ApplicationController
  #     waiting_room "presale", only: :show
  #
  #     def show
  #       hibira_pass.number # also ticket_id, expires_at
  #     end
  #   end
  #
  # Or for path prefixes in any Rack app:
  #
  #   config.middleware.use Hibira::WaitingRoom::Middleware, "/drop" => "presale"
  #
  # A visitor without a valid pass is redirected to the hosted waiting page
  # (non-GET requests get a 403). When it's their turn the page sends them
  # back with ?hibira_pass=..., which is checked, stored in an HttpOnly cookie
  # (hibira_wr_<room>) and removed from the URL.
  #
  # With config.waiting_room_fail_open (or fail_open: true), a visitor without
  # a pass is let through when the waiting page can't be reached, with
  # env["hibira.fail_open"] set and no pass.
  module WaitingRoom
    PURPOSE = "hibira-waitroom-pass."
    PARAM = "hibira_pass"
    ENV_KEY = "hibira.pass"
    FAIL_OPEN_KEY = "hibira.fail_open"
    PROBE_CACHE_SECONDS = 15

    Pass = Struct.new(:app_id, :room, :number, :ticket_id, :issued_at, :expires_at, keyword_init: true)

    @probes = {}
    @probes_lock = Mutex.new

    class << self
      # Returns the HTTP status of a GET to url, or raises on a network error.
      # Replace it in tests: Hibira::WaitingRoom.probe = ->(url, timeout) { 503 }
      attr_writer :probe

      def probe
        @probe ||= lambda do |url, timeout|
          uri = URI(url)
          Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                              open_timeout: timeout, read_timeout: timeout, write_timeout: timeout) do |http|
            http.request(Net::HTTP::Get.new(uri, "accept" => "application/json")).code.to_i
          end
        end
      end

      # True when the room's status URL answers below 500 within timeout
      # seconds. The answer is kept for 15 seconds per room.
      def reachable?(room, app_key: Hibira.config.key, host: nil, timeout: nil, now: Time.now.to_f)
        url = "#{(host || default_host).chomp('/')}/waitroom/#{escape(app_key)}/#{escape(room)}"
        cached = @probes_lock.synchronize { @probes[url] }
        return cached[0] if cached && now < cached[1]

        up = begin
          probe.call(url, timeout || Hibira.config.waiting_room_fail_open_timeout || 1.5) < 500
        rescue StandardError, Timeout::Error
          false
        end
        @probes_lock.synchronize { @probes[url] = [up, now + PROBE_CACHE_SECONDS] }
        up
      end

      # Forgets the cached reachability checks (for tests).
      def forget_probes! = @probes_lock.synchronize { @probes.clear }

      # Returns the pass's claims, or nil when it is missing, forged, expired,
      # or for another room or app. secret may be an array during a rotation.
      def verify_pass(token, secret: Hibira.config.secret, room: nil, app_id: nil, now: Time.now.to_f)
        return unless token.is_a?(String) && token.length <= 1024 && token.count(".") == 1

        payload, sig = token.split(".", 2)
        sig = decode(sig)
        return if payload.empty? || sig.nil? || sig.bytesize != 32

        message = PURPOSE + payload
        valid = Array(secret).compact.reject(&:empty?).any? do |s|
          Rack::Utils.secure_compare(OpenSSL::HMAC.digest("SHA256", s, message), sig)
        end
        return unless valid

        claims = JSON.parse(decode(payload).to_s) rescue nil
        return unless claims.is_a?(Hash) && claims["v"] == 1 && claims["exp"].is_a?(Numeric)
        return if now >= claims["exp"]
        return if room && claims["room"] != room
        return if app_id && claims["app"] != app_id.to_s

        Pass.new(app_id: claims["app"], room: claims["room"], number: claims["n"], ticket_id: claims["tid"],
                 issued_at: claims["iat"], expires_at: claims["exp"].to_i)
      end

      # The hosted waiting page address for a room.
      def url(room, return_url = nil, app_key: Hibira.config.key, host: nil, lang: nil)
        base = "#{(host || default_host).chomp('/')}/wait/#{escape(app_key)}/#{escape(room)}"
        query = { "return" => return_url, "lang" => lang }.compact
        query.empty? ? base : "#{base}?#{Rack::Utils.build_query(query)}"
      end

      # Checks a Rack request. Returns nil to let it through (the claims are in
      # env["hibira.pass"]), or the Rack response to send instead.
      def check(env, room, secret: nil, app_key: nil, host: nil, lang: nil, cookie_name: nil, fail_open: nil)
        secret ||= Hibira.config.secret
        raise MissingCredentials, "Waiting rooms need HIBIRA_APP_SECRET" if Array(secret).compact.empty?

        request = Rack::Request.new(env)
        name = cookie_name || "hibira_wr_#{room}"
        app_id = Hibira.config.app_id
        clean = url_without_pass(request)

        fresh = request.GET[PARAM]
        if fresh && (claims = verify_pass(fresh, secret: secret, room: room, app_id: app_id))
          headers = { "location" => clean, "cache-control" => "no-store" }
          Rack::Utils.set_cookie_header!(headers, name,
                                         value: fresh, path: "/", httponly: true, same_site: :lax,
                                         secure: request.ssl?, max_age: [claims.expires_at - Time.now.to_i, 0].max)
          return [302, headers, []]
        end

        claims = verify_pass(request.cookies[name], secret: secret, room: room, app_id: app_id)
        if claims
          env[ENV_KEY] = claims
          return
        end

        fail_open = Hibira.config.waiting_room_fail_open if fail_open.nil?
        if fail_open && !reachable?(room, app_key: app_key || Hibira.config.key, host: host)
          env[FAIL_OPEN_KEY] = true
          return
        end

        if %w[GET HEAD].include?(request.request_method)
          location = url(room, clean, app_key: app_key || Hibira.config.key, host: host, lang: lang)
          [302, { "location" => location, "cache-control" => "no-store" }, []]
        else
          body = JSON.generate(error: "waiting_room", message: "join the waiting room first")
          [403, { "content-type" => "application/json", "cache-control" => "no-store" }, [body]]
        end
      end

      private

      def default_host
        c = Hibira.config
        scheme = c.use_tls ? "https" : "http"
        port = c.port == (c.use_tls ? 443 : 80) ? "" : ":#{c.port}"
        "#{scheme}://#{c.host}#{port}"
      end

      def url_without_pass(request)
        query = Rack::Utils.parse_query(request.query_string).except(PARAM)
        base = request.base_url + request.path
        query.empty? ? base : "#{base}?#{Rack::Utils.build_query(query)}"
      end

      def escape(value) = Rack::Utils.escape_path(value.to_s)

      def decode(value)
        return unless value.is_a?(String) && value.match?(/\A[A-Za-z0-9_-]+\z/)

        Base64.urlsafe_decode64(value + ("=" * (-value.length % 4)))
      rescue ArgumentError
        nil
      end
    end

    # Rack middleware protecting path prefixes: { "/drop" => "presale" }. The
    # longest matching prefix wins. options: secret, app_key, host, lang,
    # fail_open.
    class Middleware
      def initialize(app, rooms, options = {})
        @app = app
        @rooms = rooms.transform_keys(&:to_s).sort_by { |prefix, _| -prefix.length }
        @options = options
      end

      def call(env)
        path = env["PATH_INFO"].to_s
        _, room = @rooms.find { |prefix, _| path == prefix || path.start_with?(prefix.end_with?("/") ? prefix : "#{prefix}/") }
        (room && WaitingRoom.check(env, room, **@options)) || @app.call(env)
      end
    end

    # Adds `waiting_room "room", only: ...` to controllers and `hibira_pass`.
    module Controller
      extend ActiveSupport::Concern

      class_methods do
        def waiting_room(room, secret: nil, app_key: nil, host: nil, lang: nil, cookie_name: nil, fail_open: nil, **filter)
          options = { secret: secret, app_key: app_key, host: host, lang: lang, cookie_name: cookie_name,
                      fail_open: fail_open }
          before_action(**filter) do
            status, headers, body = WaitingRoom.check(request.env, room, **options)
            if status
              headers.each do |k, v|
                case k
                when "content-type" then response.content_type = v
                when "location" then response.location = v
                else response.set_header(k, v)
                end
              end
              self.status = status
              self.response_body = body
            end
          end
        end
      end

      def hibira_pass = request.env[ENV_KEY]

      # True when the visitor was let in because the waiting page was down.
      def hibira_fail_open? = request.env[FAIL_OPEN_KEY] == true
    end
  end
end
