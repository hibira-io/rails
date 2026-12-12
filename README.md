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

It also includes a complete **chat backend that keeps every message in your
own database** ([Chat in your own database](#chat-in-your-own-database)).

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

## Chat in your own database

`Hibira::LocalChat` is a chat backend that stores conversations, members,
messages, read receipts, reactions and attachments in **your** database
through Active Record, with your users and your sign-in. Hibira only
delivers small "something changed" hints (`seq`, `rev`, user IDs) on private
channels, and pages read the change from your own routes. You need Hibira
Realtime, not a Chat API plan.

It serves the routes of the shared
[customer-managed chat spec](https://github.com/hibira-io/chat-ui/tree/main/spec)
(v1.1), so [`@hibira-io/chat-ui`](https://github.com/hibira-io/chat-ui)'s
`createChatClient()` and any other client of the spec work with it. CI runs
the spec's cross-framework conformance suite against it on SQLite,
PostgreSQL and MySQL.

```sh
bin/rails generate hibira:chat     # migration + config.local_chat.enabled = true
bin/rails db:migrate
bin/rails hibira:chat:outbox       # the worker that publishes hints (keep it running)
```

```js
import Pusher from "pusher-js"
import { createChatClient, createConversation } from "@hibira-io/chat-ui"

const csrf = document.querySelector("meta[name=csrf-token]").content
const chat = createChatClient({ baseUrl: "/api/chat", headers: () => ({ "X-CSRF-Token": csrf }) })
const pusher = new Pusher(key, { cluster: "hkg", wsHost: "ws.hibira.io", forceTLS: true,
  channelAuthorization: { endpoint: "/hibira/auth", headers: { "X-CSRF-Token": csrf } } })
const { channel, load, send } = chat.forConversation(conversationId)
createConversation({ pusher, channel, me: String(userId), load, send }).start()
```

### What you get

| | |
|---|---|
| Conversations | direct (one per pair, also under races) and groups; `private`/`public` groups; title, metadata; per-member mute and archive |
| Members | `owner`/`admin`/`member`; add, remove, leave; when the owner leaves, an admin (or the longest member) takes over |
| Messages | send with idempotent `client_id`, gap-free `seq` under concurrency, sync (`after` + `since_rev`), history (`before`), edit (sender only), delete (sender or admin; keeps `seq`), replies, mentions, system messages, search |
| Read receipts | `last_read_seq` per member, never moves backwards; unread counts leave out your own, deleted and system messages |
| Reactions | per user and emoji, idempotent |
| Attachments | Active Storage, downloaded only by members through an authorized route |
| Hints | `message`, `message.updated`, `message.deleted`, `reaction`, `read`, `member.removed` on `private-chat.{id}`; `conversation`, `conversation.removed` on `private-chat-user.{user}`; `typing` (not stored) |
| Channel auth | members only for `private-chat.{id}` and `presence-chat.{id}`, `private-chat-user.{id}` for that user only, through `POST /hibira/auth` or `POST /api/chat/auth` |

The generated migration creates `chat_conversations`,
`chat_conversation_members`, `chat_messages`, `chat_reactions`,
`chat_attachments`, `chat_mentions`, `chat_pins`, `chat_moderations`,
`chat_blocks` and `chat_outbox` (`--prefix` to change it). User IDs are
strings, so integer, UUID and string keys all work, and no foreign key
points at your users table. On MySQL the ID and emoji columns use
`utf8mb4_bin`, so `Bob` and `bob`, or 👍 and 😀, stay different.

### How a message travels

1. The browser posts to your route as the signed-in user. Non-members get
   **404** on every conversation route, so IDs can't be probed.
2. One transaction bumps the conversation's `rev`/`last_seq` (the row lock
   gives each message the next `seq`), stores the message and writes the hint
   rows to `chat_outbox`. A rolled-back change publishes nothing.
3. After the commit one Active Job publishes that transaction's hints
   (`publish: :after_commit`, the default). What fails stays in the outbox
   for `bin/rails hibira:chat:outbox`, which claims rows with a lease (run as
   many as you like), retries with exponential backoff and jitter (1 s
   doubling to 5 min, 12 tries) and then keeps the row as dead for you to
   inspect. With `publish: :worker` only the worker publishes.
4. Pages get the hint, compare `seq`/`rev` and load what they miss from your
   route. A lost hint costs only a later poll: your database is the source of
   truth, and a Hibira outage never loses a message. Hints are delivered at
   least once, never claimed to be exactly once.

Hints never carry message text, names or files. Nothing sends message
content to any outside service unless you add it yourself, and local errors
are errors: the gem never falls back to the Hibira Chat API.

### Your users, tenants and rules

```ruby
Hibira.configure do |config|
  config.local_chat.enabled = true
  # Bearer tokens for mobile apps (no CSRF check); otherwise current_user,
  # with Rails' CSRF check on writes.
  config.local_chat.authenticate = ->(c) { User.find_by_api_token(c.request.authorization&.delete_prefix("Bearer ")) }
  config.local_chat.identity = ->(user) { { id: user.id.to_s, name: user.display_name, avatar_url: user.avatar_url } }
  # Which user IDs exist and may be added (scope it to an organisation):
  config.local_chat.users = ->(ids, c) { c.current_org.users.where(id: ids).to_h { |u| [u.id.to_s, { id: u.id.to_s, name: u.name }] } }
  # Every query scoped by tenant; other tenants' conversations are 404.
  config.local_chat.tenant = ->(c) { c.current_org&.id }
  # Extra rules (Pundit, CanCanCan, ...): false refuses with 403.
  config.local_chat.policy = ->(c, action, conversation, message) { true }
end
```

From your own code, for example a job:
`Hibira::LocalChat::Chat.new(user_id: user.id).system_message(conversation_id, "Order shipped")`.

### Chat settings

`config.local_chat`:

| Setting | Default |
|---|---|
| `enabled` | `false` (the generator turns it on) |
| `route_prefix`, `table_prefix` | `"api/chat"`, `"chat_"` |
| `authenticate`, `current_user` | none, `current_user` or `Current.user` |
| `identity`, `users`, `user_class` | `id`, `name` (or first + last name, or email); `"User"` |
| `tenant`, `policy` | none |
| `publish`, `queue` | `:after_commit` (or `:worker`), `:default` |
| `outbox_lease_seconds`, `outbox_max_attempts` | 30, 12 |
| `outbox_backoff_base`, `outbox_backoff_cap`, `outbox_keep_hours` | 1.0, 300.0 seconds, 24 |
| `terminate_removed` | `false`; `true` also closes a removed member's Hibira connections (apps using `pusher:signin` with the same user IDs) |
| `max_text`, `max_metadata_bytes`, `max_members` | 4000, 8192, 500 |
| `max_upload_bytes`, `allowed_upload_types` | 10 MB, any |
| `sends_per_minute`, `reads_per_minute` | 30, 120 per user, in `Rails.cache` (`nil` turns one off) |

### Tasks

```sh
bin/rails hibira:chat:outbox                  # worker (ONCE=1 for one pass, from cron)
bin/rails hibira:chat:outbox:status           # {"pending", "due", "dead", ...}
bin/rails hibira:chat:outbox:retry_dead
bin/rails hibira:chat:prune                   # old outbox rows, unattached uploads
MESSAGES_OLDER_THAN_DAYS=365 bin/rails hibira:chat:prune   # also old messages, only when you ask
```

### Which chat should I use?

| | `Hibira::LocalChat` (your database) | `Hibira::Chat` (Chat API, managed) |
|---|---|---|
| Messages stored | in your database | by Hibira |
| Users | your users and sign-in | user tokens your app issues |
| Needs | Hibira Realtime | a Chat API plan |
| Mobile UI kits | any client of the spec | the Hibira UI kits |

中文摘要：`bin/rails generate hibira:chat` 加上 migration 並開啟 `config.local_chat`，就有一套完整的聊天後端：對話、成員、訊息、已讀、表情回應、附件（Active Storage）都用 Active Record 存在你自己的資料庫，登入沿用 `current_user`（或你自己的 token）。Hibira 只在私有頻道傳「有變更」的提示（seq、rev、使用者 ID），不傳訊息內容。變更與提示寫在同一個交易（outbox），commit 後由 Active Job 發布，失敗的由 `bin/rails hibira:chat:outbox` 以租約、指數退避重試，多次失敗的列會保留供檢查。非成員一律回 404，頻道授權只給目前成員；支援多租戶、自訂權限、速率限制與 MySQL 二進位排序。CI 在 SQLite、PostgreSQL、MySQL 上跑跨框架相容性測試。不需要 Chat API 方案，本地失敗也絕不會改用託管聊天。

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
| `local_chat` | | see [Chat settings](#chat-settings) |

Values set in `Hibira.configure` win over the environment, which wins over
credentials.

## License

MIT
