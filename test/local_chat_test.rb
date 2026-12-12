# frozen_string_literal: true

require "test_helper"

# Customer-managed chat (Hibira::LocalChat). The HTTP contract itself is
# also checked by the cross-framework conformance suite in CI.
class LocalChatTest < ActionDispatch::IntegrationTest
  include HibiraTestHelpers

  LC = Hibira::LocalChat

  class FakeHibira
    attr_reader :sent, :terminated
    attr_accessor :fail

    def initialize
      @sent = []
      @terminated = []
    end

    def trigger(channel, event, data, _params = {})
      raise fail if fail

      @sent << [channel, event, data]
    end

    def trigger_batch(*events)
      raise fail if fail

      events.flatten.each { |e| @sent << [e[:channel], e[:name], e[:data]] }
    end

    def post(path, _params)
      raise fail if fail

      @terminated << path
    end
  end

  def setup
    super
    [LC::Reaction, LC::Mention, LC::Attachment, LC::Message, LC::Member, LC::Block, LC::OutboxEvent,
     LC::Conversation, Person].each(&:delete_all)
    @people = %w[alice bob carol tina].to_h { |n| [n, Person.create!(name: n, tenant: n == "tina" ? "t2" : nil)] }
    configure_chat
    Rails.application.reload_routes! # other tests redraw the routes without the chat
  end

  def configure_chat(**extra)
    chat = Hibira.config.local_chat
    chat.enabled = true
    chat.user_class = "Person"
    chat.publish = :worker
    chat.sends_per_minute = nil
    chat.reads_per_minute = nil
    chat.authenticate = lambda do |controller|
      name = controller.request.authorization.to_s[/\ABearer test-(\w+)\z/, 1]
      name && Person.find_by(name: name)
    end
    chat.tenant = ->(controller) { controller.request.authorization.to_s.end_with?("tina") ? "t2" : nil }
    extra.each { |k, v| chat.public_send("#{k}=", v) }
  end

  def id(name) = @people.fetch(name).id.to_s

  def api(who, method, path, body = nil, query = nil)
    url = "/api/chat#{path}"
    url += "?#{query.to_query}" if query
    headers = { "Authorization" => "Bearer test-#{who}", "Accept" => "application/json" }
    if body
      headers["Content-Type"] = "application/json"
      send(method, url, params: body.to_json, headers: headers)
    else
      send(method, url, headers: headers)
    end
    [response.status, response.body.present? ? JSON.parse(response.body) : nil]
  end

  def direct
    @direct ||= api("alice", :post, "/conversations", { type: "direct", members: [id("bob")] }).last["conversation"]
  end

  test "401 without a user, /me with one" do
    get "/api/chat/me"
    assert_response :unauthorized
    assert_equal "unauthenticated", response.parsed_body.dig("error", "code")
    status, data = api("alice", :get, "/me")
    assert_equal 200, status
    assert_equal({ "id" => id("alice"), "name" => "alice", "avatar_url" => nil }, data["user"])
    assert_equal "private-chat-user.#{id('alice')}", data["user_channel"]
  end

  test "a send writes the message and a text-free hint in one transaction" do
    status, data = api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "secret text", client_id: "c1" })
    assert_equal 201, status
    msg = data["message"]
    assert_equal [1, "secret text", id("alice")], msg.values_at("seq", "text", "sender")
    hint = LC::OutboxEvent.find_by(event: "message")
    assert_equal "private-chat.#{direct['id']}", hint.channel
    assert_equal({ "seq" => 1, "from" => id("alice"), "rev" => msg["rev"] }, hint.payload)
    refute LC::OutboxEvent.all.any? { |r| r.payload.to_json.include?("secret") }
  end

  test "a rolled-back send leaves no message and no hint" do
    conv = direct
    before = LC::OutboxEvent.count
    status, data = api("alice", :post, "/conversations/#{conv["id"]}/messages", { text: "x", attachments: ["01NOPE"] })
    assert_equal 422, status
    assert_equal "invalid", data.dig("error", "code")
    assert_equal 0, LC::Message.count
    assert_equal before, LC::OutboxEvent.count
    assert_equal 0, LC::Conversation.find(direct["id"]).last_seq
  end

  test "outsiders get 404, channel auth is for members only" do
    assert_equal 404, api("carol", :get, "/conversations/#{direct['id']}").first
    assert_equal 404, api("carol", :get, "/conversations/#{direct['id']}/messages").first

    auth = lambda do |who, channel|
      post "/api/chat/auth", params: { socket_id: "1.2", channel_name: channel },
                             headers: { "Authorization" => "Bearer test-#{who}" }
      response.status
    end
    assert_equal 200, auth.call("alice", "private-chat.#{direct['id']}")
    assert_equal 200, auth.call("bob", "presence-chat.#{direct['id']}")
    assert_equal 403, auth.call("carol", "private-chat.#{direct['id']}")
    assert_equal 200, auth.call("alice", "private-chat-user.#{id('alice')}")
    assert_equal 403, auth.call("alice", "private-chat-user.#{id('bob')}")
  end

  test "chat channels through the existing /hibira/auth endpoint" do
    post "/hibira/auth", params: { socket_id: "1.2", channel_name: "private-chat.#{direct['id']}" },
                         headers: { "Authorization" => "Bearer test-bob" }
    assert_response :ok
    assert_match(/\Atest-key:/, response.parsed_body["auth"])
    post "/hibira/auth", params: { socket_id: "1.2", channel_name: "private-chat.#{direct['id']}" },
                         headers: { "Authorization" => "Bearer test-carol" }
    assert_response :forbidden
  end

  test "session users need a CSRF token for writes" do
    configure_chat(authenticate: nil,
                   current_user: ->(c) { Person.find_by(name: c.request.headers["X-Person"]) })
    ActionController::Base.allow_forgery_protection = true
    conv = LC::Chat.new(user_id: id("alice")).create_conversation({ "type" => "direct", "members" => [id("bob")] }).first
    get "/api/chat/conversations/#{conv.id}/messages", headers: { "X-Person" => "alice" }
    assert_response :ok
    post "/api/chat/conversations/#{conv.id}/messages", params: { text: "hi" }.to_json,
                                                        headers: { "X-Person" => "alice", "Content-Type" => "application/json" }
    assert_response :forbidden
    assert_equal "forbidden", response.parsed_body.dig("error", "code")
  ensure
    ActionController::Base.allow_forgery_protection = false
  end

  test "bearer-token writes skip the CSRF check" do
    ActionController::Base.allow_forgery_protection = true
    status, = api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "token" })
    assert_equal 201, status
  ensure
    ActionController::Base.allow_forgery_protection = false
  end

  test "tenants are isolated" do
    assert_equal 404, api("tina", :get, "/conversations/#{direct['id']}").first
    assert_equal [], api("tina", :get, "/conversations").last["conversations"]
  end

  test "the policy hook can refuse" do
    configure_chat(policy: ->(_c, action, _conv, _msg) { action != "send" })
    assert_equal 403, api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "no" }).first
  end

  test "unknown member IDs are refused" do
    status, data = api("alice", :post, "/conversations", { type: "group", members: ["999999"] })
    assert_equal 422, status
    assert_includes data.dig("error", "message"), "999999"
  end

  test "rate limits answer 429 with Retry-After" do
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    direct
    configure_chat(sends_per_minute: 2)
    2.times { |i| assert_equal 201, api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "m#{i}" }).first }
    assert_equal 429, api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "x" }).first
    assert_operator response.headers["Retry-After"].to_i, :>, 0
  ensure
    Rails.cache = previous
  end

  test "removing a member hints, revokes and can terminate connections" do
    configure_chat(terminate_removed: true)
    conv = api("alice", :post, "/conversations", { type: "group", title: "G", members: [id("bob")] }).last["conversation"]
    assert_equal 204, api("alice", :delete, "/conversations/#{conv['id']}/members/#{id('bob')}").first
    events = LC::OutboxEvent.pluck(:channel, :event)
    assert_includes events, ["private-chat.#{conv['id']}", "member.removed"]
    assert_includes events, ["private-chat-user.#{id('bob')}", "conversation.removed"]
    assert_includes events, ["user:#{id('bob')}", LC::Outbox::TERMINATE]
    assert_equal 404, api("bob", :get, "/conversations/#{conv['id']}").first

    conv2 = api("alice", :post, "/conversations", { type: "group", members: [id("bob")] }).last["conversation"]
    assert_equal 204, api("alice", :delete, "/conversations/#{conv2['id']}/members/#{id('alice')}").first
    assert_equal "owner", LC::Member.find_by(conversation_id: conv2["id"], user_id: id("bob")).role
  end

  test "attachments use Active Storage and are for members only" do
    file = Rack::Test::UploadedFile.new(StringIO.new("hello"), "text/plain", original_filename: "note.txt")
    post "/api/chat/conversations/#{direct['id']}/attachments", params: { file: file },
                                                               headers: { "Authorization" => "Bearer test-alice" }
    assert_response :created
    att = response.parsed_body["attachment"]
    assert_equal ["note.txt", "text/plain", 5], att.values_at("name", "mime", "size")
    assert_equal 404, api("bob", :get, "/attachments/#{att['id']}").first
    status, data = api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "", attachments: [att["id"]] })
    assert_equal 201, status
    assert_equal att["id"], data["message"]["attachments"][0]["id"]
    get att["url"], headers: { "Authorization" => "Bearer test-bob" }
    assert_response :ok
    assert_equal "hello", response.body
    assert_equal 404, api("carol", :get, "/attachments/#{att['id']}").first
  end

  test "the worker backs off, dead-letters and retries" do
    configure_chat(outbox_max_attempts: 2)
    api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "hi" })
    fake = FakeHibira.new
    fake.fail = Pusher::Error.new("Unknown error (status code 503)")
    _ok, failed = LC::Outbox.publish(client: fake)
    assert_operator failed, :>, 0
    row = LC::OutboxEvent.find_by(event: "message")
    assert_equal 1, row.attempts
    assert_operator row.available_at, :>, Time.current
    assert_equal "Pusher::Error (HTTP 503)", row.last_error
    assert_equal [0, 0], LC::Outbox.publish(client: fake)
    LC::OutboxEvent.update_all(available_at: Time.current)
    LC::Outbox.publish(client: fake)
    assert row.reload.dead_at
    assert_operator LC::Outbox.retry_dead, :>=, 1
    fake.fail = nil
    ok, failed = LC::Outbox.publish(client: fake)
    assert_equal 0, failed
    assert_operator ok, :>=, 1
    assert_includes fake.sent.map(&:first), "private-chat.#{direct['id']}"
    assert_equal 0, LC::Outbox.status[:pending]
  end

  test "leases stop two workers publishing the same row" do
    api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "hi" })
    first = LC::Outbox.claim
    assert first.any?
    assert_empty LC::Outbox.claim
    LC::OutboxEvent.update_all(claimed_until: 1.second.ago)
    assert_equal first.map(&:id).sort, LC::Outbox.claim.map(&:id).sort
  end

  test "system messages are never unread" do
    LC::Chat.new(user_id: id("alice")).system_message(direct["id"], "Alice started the chat")
    conv = api("bob", :get, "/conversations").last["conversations"].first
    assert_equal [0, 1], conv.values_at("unread", "last_seq")
    msg = api("bob", :get, "/conversations/#{direct['id']}/messages").last["messages"].first
    assert_equal ["system", nil], msg.values_at("kind", "sender")
  end
end

# Real commits (no test transaction), so after-commit publishing runs as in
# production.
class LocalChatCommitTest < LocalChatTest
  include ActiveJob::TestHelper
  self.use_transactional_tests = false if respond_to?(:use_transactional_tests=)

  def self.runnable_methods = %w[test_publishing_after_commit test_a_rollback_publishes_nothing_and_leaves_nothing_behind]

  def teardown
    [LC::Reaction, LC::Mention, LC::Attachment, LC::Message, LC::Member, LC::Block, LC::OutboxEvent,
     LC::Conversation, Person].each(&:delete_all)
    super
  end

  def test_publishing_after_commit
    configure_chat(publish: :after_commit)
    events = stub_events
    stub_request(:post, %r{\Ahttps://ws\.hibira\.io/apps/1/batch_events}).to_return do |request|
      JSON.parse(request.body)["batch"].each { |e| events << e }
      { status: 200, body: "{}" }
    end
    perform_enqueued_jobs do
      api("alice", :post, "/conversations/#{direct['id']}/messages", { text: "do not leak me" })
    end
    assert(events.any? { |e| e["name"] == "message" && Array(e["channels"] || e["channel"]).include?("private-chat.#{direct['id']}") })
    refute_includes events.to_json, "do not leak me"
    assert LC::OutboxEvent.where(event: "message").where.not(published_at: nil).exists?
  end


  def test_a_rollback_publishes_nothing_and_leaves_nothing_behind
    configure_chat(publish: :after_commit)
    calls = []
    LC::Outbox.stub(:publish_later, ->(ids) { calls << ids }) do
      conv = direct
      calls.clear
      status, = api("alice", :post, "/conversations/#{conv['id']}/messages", { text: "x", attachments: ["01NOPE"] })
      assert_equal 422, status
      assert_empty calls
      assert_empty(Thread.current[:hibira_chat_outbox] || {})
      api("alice", :post, "/conversations/#{conv['id']}/messages", { text: "ok" })
    end
    assert_equal 1, calls.size
    assert_equal LC::OutboxEvent.where(published_at: nil).order(:id).last(3).map(&:id), calls.first
  end
end
