# hibira-rails

![hibira-rails](.github/cover.jpg)

[![ci](https://github.com/hibira-io/rails/actions/workflows/ci.yml/badge.svg)](https://github.com/hibira-io/rails/actions/workflows/ci.yml)

Hotwire Turbo Streams over [Hibira](https://hibira.io), with no Action Cable
server, Redis or Solid Cable to run.

Hibira is a hosted realtime service that speaks the Pusher Channels protocol.
This gem sends every Turbo Stream broadcast your app already makes through
Hibira, and makes `turbo_stream_from` subscribe through it. Your models and
views stay as they are. It also signs your own private and presence
channels, verifies webhooks and serves push notification tokens.

Supports Rails 7.0 to 8.1 (Ruby 3.1+) and turbo-rails 1.5 to 2.

## Install

```sh
bundle add hibira-rails
bin/rails generate hibira:install
```

The generator writes `config/initializers/hibira.rb`, pins `pusher-js` (or
installs it with your package manager in a jsbundling app) and imports the
`hibira/turbo` module after `@hotwired/turbo-rails` in
`app/javascript/application.js`.

Copy the app ID, key and secret from your app page on
[hibira.io/portal](https://hibira.io/portal) (the free plan needs no card)
into the environment:

```sh
HIBIRA_APP_ID=your-app-id
HIBIRA_APP_KEY=your-app-key
HIBIRA_APP_SECRET=your-app-secret
```

or into `bin/rails credentials:edit`:

```yaml
hibira:
  app_id: your-app-id
  key: your-app-key
  secret: your-app-secret
```

The secret is shown only once, when you create the app; the app ID and key
stay under Overview → Credentials. On the Free plan, allowed origins can't be
`*`: add every origin your pages load from (`http://localhost:3000` while
developing, plus your production domain), or browsers are refused.

Then check them:

```sh
bin/rails hibira:check
```

## Turbo Streams

Nothing changes in your code. This model and view, straight from the Turbo
handbook, now update every open page through Hibira:

```ruby
class Message < ApplicationRecord
  belongs_to :room
  broadcasts_to :room
end
```

```erb
<%= turbo_stream_from @room %>
<div id="messages"><%= render @room.messages %></div>
```

`broadcast_append_to`, `broadcast_replace_later_to`, `broadcasts_refreshes`
and the rest all go through Hibira, from requests and from Active Job alike.

Each Turbo stream maps to one private channel. `turbo_stream_from` renders a
`<hibira-turbo-stream-source>` element holding the signed stream name, and the
browser can only subscribe with it (checked at `POST /hibira/turbo/auth`), the
same rule Action Cable applies. The app secret never leaves the server.

Turbo goes through Hibira whenever the credentials are set, except in the
test environment, where Turbo's `assert_turbo_stream_broadcasts` keeps working
on Action Cable. Force it either way:

```ruby
Hibira.configure do |config|
  config.turbo = true # or false
end
```

A `turbo_stream_from` with a custom Action Cable channel
(`turbo_stream_from @room, channel: RoomChannel`) still uses Action Cable.

### Large broadcasts

Each plan has an event size limit (4 KB on Free). When a Turbo Stream is
larger, the gem sends a Turbo 8 page refresh instead, so open pages still
catch up. For pages with long lists, `broadcasts_refreshes` with
`turbo_refreshes_with method: :morph` keeps every broadcast tiny:

```ruby
class Room < ApplicationRecord
  broadcasts_refreshes
end
```

Set `config.oversize = :log` to drop large broadcasts instead, or `:raise`
to raise `Hibira::PayloadTooLarge`.

## Your own channels

`Hibira.trigger` is the pusher-http-ruby client, already pointed at Hibira:

```ruby
Hibira.trigger("orders", "order-shipped", { id: 1024 })
Hibira.client.channel_info("presence-room.1", info: "user_count")
```

To sign private and presence channels, set `authorize_channel`. It receives
the channel name and the controller, which inherits from your
`ApplicationController`, so `current_user` and CSRF protection work as usual:

```ruby
Hibira.configure do |config|
  config.authorize_channel = lambda do |channel, controller|
    user = controller.send(:current_user)
    case channel
    when /\Aprivate-user\.(\d+)\z/ then user&.id == $1.to_i
    when /\Apresence-room\.(\d+)\z/ then user && { user_id: user.id, user_info: { name: user.name } }
    end
  end
end
```

In the browser, reuse the client the Turbo module created:

```erb
<%# in your layout, for pages without turbo_stream_from %>
<%= hibira_meta_tags %>
```

```js
import { hibira } from "hibira/turbo"

hibira().subscribe("private-user.42").bind("order-shipped", (order) => console.log(order))
```

It authorizes at `POST /hibira/auth` with the page's CSRF token. For presence
rooms with thousands of members, use a `presence-large-*` channel and
[`@hibira-io/large-presence`](https://github.com/hibira-io/large-presence-js).

## Webhooks

Add `https://your-app.example.com/hibira/webhooks` on your app page →
Webhooks, then handle events in an initializer:

```ruby
Hibira.on_webhook("channel_vacated") do |event|
  Room.find_by(channel: event["channel"])&.close!
end

Hibira.on_webhook { |event| Rails.logger.info("Hibira: #{event['name']}") } # every event
```

The signature is checked against your app secret. While a rotated-out secret
is in its grace period, Hibira also signs with the old one
(`X-Hibira-Previous-Signature`), so webhooks keep arriving until you
redeploy. Each event is also instrumented as `webhook.hibira` with
`ActiveSupport::Notifications`.

## Push notifications

Enable push on your app page (Push notifications), upload your APNs key or
FCM service account there, add `gem "pusher-push-notifications"` and set:

```sh
HIBIRA_PUSH_INSTANCE_ID=your-instance-id
HIBIRA_PUSH_SECRET_KEY=your-secret-key
```

```ruby
Hibira.push.publish_to_users(
  users: [order.user_id.to_s],
  payload: {
    apns: { aps: { alert: { title: "Order shipped", body: "Order ##{order.id} is on its way." } } },
    fcm: { notification: { title: "Order shipped", body: "Order ##{order.id} is on its way." } },
    web: { notification: { title: "Order shipped", body: "Order ##{order.id} is on its way.", deep_link: order_url(order) } }
  }
)
```

`GET /hibira/push/token?user_id=…` returns a user token for `setUserId` in the
web, Android and iOS SDKs. It answers only for the signed-in user
(`current_user` or `Current.user`; change it with `config.push_user_id`).

## Waiting room

Put a [Hibira waiting room](https://github.com/hibira-io/waiting-room) in front
of a ticket drop or launch page. Visitors without a pass are sent to the hosted
queue page; when it's their turn they come back with a signed pass, which is
checked and kept in an HttpOnly cookie.

```ruby
class DropsController < ApplicationController
  waiting_room "presale", only: :show

  def show
    @number = hibira_pass.number # also ticket_id, expires_at
  end
end
```

Or protect path prefixes in any Rack app:

```ruby
# config/application.rb
config.middleware.use Hibira::WaitingRoom::Middleware, "/drop" => "presale"
```

Non-GET requests without a pass get a `403`. Create the room (rate, start
time, `return_urls`) with the
[waiting rooms API](https://github.com/hibira-io/pusher-server/blob/master/docs/waiting-rooms.md).
A pass is valid for 30 minutes by default and works in any browser; if each
queue number may check out once, record `hibira_pass.ticket_id` and refuse a
repeat. `Hibira::WaitingRoom.verify_pass(token, room: "presale")` checks a pass
anywhere else.

Set `config.waiting_room_fail_open = true` (or `HIBIRA_WAITING_ROOM_FAIL_OPEN=1`)
to let visitors without a pass through when the waiting page can't be reached.
Before sending a visitor to the queue, the room's status URL is checked
(`config.waiting_room_fail_open_timeout`, 1.5 s by default, cached for 15 s);
a timeout, network error or 5xx lets the request through with
`hibira_fail_open?` true and no `hibira_pass`. It is off by default, so the
queue stays strict unless you choose availability over order.
`waiting_room "presale", fail_open: true` turns it on for one controller.

中文摘要：在搶票或限量開賣的 controller 加上 `waiting_room "presale"`（或用 Rack middleware 保護路徑），沒有 pass 的訪客會被導到 Hibira 託管的排隊頁，輪到時帶著簽名 pass 回來並存成 HttpOnly cookie。設定 `waiting_room_fail_open = true` 後，若 Hibira 排隊頁連不上（逾時、網路錯誤或 5xx），訪客會直接放行（`hibira_fail_open?`），預設關閉。

## Live Chat

Put the [Hibira Live Chat](https://hibira.io/live-chat) widget on every page, and
let signed-in users chat as themselves. In your layout, before `</body>`:

```erb
<%= hibira_live_chat %>
```

Set `HIBIRA_LIVECHAT_WORKSPACE` (or `config.livechat_workspace`) to the
workspace ID from Live Chat › Settings › Widget. With
`HIBIRA_LIVECHAT_IDENTITY_SECRET` set too (Verified visitors, Starter plan and
up), `current_user` (or `Current.user`) is sent with `data-user-hash`, an
HMAC of their ID, so the inbox shows their name and email and nobody can
pretend to be them. Options: `hibira_live_chat(color: "#0a7", lang: "ja", launcher: false, nonce: content_security_policy_nonce)`.
`config.livechat_describe_user` changes which name and email are sent, and
`Hibira::LiveChat.identity(user)` returns the fields for
`HibiraLiveChat.identify()` in an SPA.

中文摘要：在 layout 加 `<%= hibira_live_chat %>` 就會放上 Hibira Live Chat 聊天視窗；設定 identity secret 後，已登入的使用者會以 HMAC 簽名的身分聊天，客服看得到姓名與 email，別人也無法冒充。

## Approvals

Ask a person for a decision from a controller, a job or an agent
([Hibira Approvals](https://hibira.io/approvals)), then act on the answer:

```ruby
approval = Hibira.request_approval(
  title: "Refund order #1042 for $89?",
  details: "Customer says the parcel arrived damaged.",
  options: %w[Refund Decline],          # the first option approves
  channel: "private-ops",               # optional: an "approval" event on request and decision
  expires_in_minutes: 120
)
# share approval["url"] with whoever decides, then
approval = Hibira.wait_for_approval(approval["approval_id"], timeout: 600)
refund! if approval["status"] == "approved"
```

`Hibira.approval(id, wait: 25)` reads one status, holding the request up to
25 seconds until it is answered. API errors raise `Hibira::Approvals::Error`
with `status` and the API's message. When an approver asks a question
instead of deciding (`approval["awaiting_reply"]`), answer with
`Hibira.reply_to_approval(id, message: "...")`. `approvers:`, `quorum:` and
`callback_url:` are passed through for Approvals workspaces.

中文摘要：`Hibira.request_approval` 從 controller、背景工作或 AI agent 發出需要人決定的請求，把回傳的 `url` 分享給決策者，再用 `Hibira.wait_for_approval` 等待結果（approved、rejected 或 expired）。

## Chat API

Conversations with stored history, read receipts and offline push
([Chat API](https://hibira.io/chat-api)). Users receive `chat.*` events on
`#server-to-user-<id>` after `pusher.signin()`.

```ruby
Hibira::Chat.put_conversation("order-42", name: "Order #42", members: %w[ann support])
Hibira::Chat.send_message("order-42", "ann", "Where is my parcel?")
page = Hibira::Chat.list_messages("order-42", after: 0, limit: 50)
Hibira::Chat.mark_read("order-42", "support", 12)
Hibira::Chat.system_message("order-42", "Support joined")
inbox = Hibira::Chat.user_conversations("ann", limit: 20)

# Any other Chat API route, signed:
Hibira::Chat.request("POST", "/conversations/order-42/typing", body: { user_id: "ann" })
```

API errors raise `Hibira::Chat::Error` with `status` and the API's message.

中文摘要：`Hibira::Chat` 從 Rails 伺服器呼叫 Chat API，建立對話、送訊息、讀取歷史、標記已讀；其他路由用 `Hibira::Chat.request`。

## Settings

| Setting | Environment | Default |
| --- | --- | --- |
| `app_id`, `key`, `secret` | `HIBIRA_APP_ID`, `HIBIRA_APP_KEY`, `HIBIRA_APP_SECRET` | |
| `host` | `HIBIRA_HOST` | `ws.hibira.io` (or `ws-<cluster>.hibira.io`, as shown on your app page) |
| `port`, `use_tls` | `HIBIRA_PORT`, `HIBIRA_USE_TLS` | `443`, `true` |
| `turbo` | | `:auto` |
| `oversize` | | `:refresh` |
| `authorize_channel` | | refuses all |
| `push_instance_id`, `push_secret_key` | `HIBIRA_PUSH_INSTANCE_ID`, `HIBIRA_PUSH_SECRET_KEY` | |
| `push_endpoint` | `HIBIRA_PUSH_ENDPOINT` | `https://<host>` |
| `push_user_id` | | `current_user&.id` or `Current.user&.id` |
| `parent_controller` | | `"ApplicationController"` |
| `draw_routes`, `route_prefix` | | `true`, `"hibira"` |
| `client_options` | | `{}` (passed to `Pusher::Client.new`) |
| `livechat_workspace`, `livechat_identity_secret` | `HIBIRA_LIVECHAT_WORKSPACE`, `HIBIRA_LIVECHAT_IDENTITY_SECRET` | |
| `livechat_user`, `livechat_describe_user` | | `current_user` or `Current.user`; its `id`, `name` and `email` |

Values set in `Hibira.configure` win over the environment, which wins over
credentials.

## License

MIT
