# Changelog

## Unreleased (0.6.0)

- **Chat in your own database** (`Hibira::LocalChat`): a customer-managed chat backend that implements the shared customer-managed chat spec v1.1 (hibira-io/chat-ui `spec/`). `bin/rails generate hibira:chat` adds the migration (tables per `spec/schema.md`, `utf8mb4_bin` ID/emoji columns on MySQL) and turns it on. Conversations (direct and group), members and roles, messages (idempotent `client_id`, gap-free `seq`, sync with `after` + `since_rev`, history, edit, delete, replies, mentions, system messages, search), read receipts and unread counts, reactions and Active Storage attachments, through Active Record with your users. Hints (`seq`/`rev` only, never message text) go through a transactional outbox: one Active Job per committed transaction, and `bin/rails hibira:chat:outbox` retries with leases, exponential backoff and a dead letter (`:status`, `:retry_dead`, `hibira:chat:prune`). Channel auth for `private-chat.*`, `presence-chat.*` and `private-chat-user.*` through `/hibira/auth` and `/api/chat/auth`. Tenant scoping, policy hook, rate limits. Passes the conformance suite on SQLite, PostgreSQL and MySQL in CI. Apps that don't load Active Record or Active Job are unaffected (the chat's models and job aren't autoloaded).
- Live Chat's widget script now loads from `https://api.hibira.io/live-chat/w/v1.js`, Live Chat's new address. The old `https://chat.hibira.io/w/v1.js` keeps working; sites with a Content Security Policy should allow `https://api.hibira.io`.

## 0.5.0

- Waiting rooms: `config.waiting_room_fail_open` (env `HIBIRA_WAITING_ROOM_FAIL_OPEN`, off by default) lets visitors without a pass through when the Hibira waiting page can't be reached (timeout, network error or 5xx, checked with a 1.5 s timeout and cached 15 s). `hibira_fail_open?` / `env["hibira.fail_open"]` mark those requests; `fail_open:` works per controller or middleware.

## 0.4.0

- Fix: API requests are signed over the decoded path, as the server checks them, so IDs with a space or `/` no longer answer 401.
- Chat API: `Hibira::Chat` (`put_conversation`, `get_conversation`, `delete_conversation`, `add_members`, `remove_member`, `send_message`, `list_messages`, `mark_read`, `system_message`, `user_conversations`, and `request` for any other route).

## 0.3.0

- Approvals: `Hibira.request_approval(title:, ...)`, `Hibira.approval(id, wait:)` and `Hibira.wait_for_approval(id)` and `Hibira.reply_to_approval(id, message:)` ask a person for a decision and read the answer.
- Live Chat: `<%= hibira_live_chat %>` puts the Hibira Live Chat widget on the page; with `HIBIRA_LIVECHAT_IDENTITY_SECRET` the signed-in user is a verified visitor (`data-user-hash`). `Hibira::LiveChat.identity` and `.user_hash` for SPAs.

## 0.2.0

- Waiting rooms: `waiting_room "presale", only: :show` in controllers and
  `Hibira::WaitingRoom::Middleware` for path prefixes send visitors without a
  pass to the Hibira queue and let them in with a signed pass kept in an
  HttpOnly cookie (`hibira_pass` in the controller).
  `Hibira::WaitingRoom.verify_pass` checks a pass anywhere.

## 0.1.1

- README: cover image and screenshots.

## 0.1.0

- Turbo Streams over Hibira: every Turbo broadcast (`broadcasts_to`,
  `broadcast_*_to`, `broadcasts_refreshes`, the `_later` jobs) goes to a
  private Hibira channel, and `turbo_stream_from` subscribes through Hibira.
  No Action Cable server or Redis needed.
- Broadcasts over the app's event size limit are sent as a Turbo page refresh
  (`config.oversize`).
- Channel auth for your own private and presence channels
  (`config.authorize_channel`, `POST /hibira/auth`).
- Verified webhooks, including the previous secret during rotation
  (`Hibira.on_webhook`, `POST /hibira/webhooks`).
- `Hibira.push` and push user tokens (`GET /hibira/push/token`).
- `bin/rails generate hibira:install` and `bin/rails hibira:check`.
- Rails 7.0 to 8.1.
