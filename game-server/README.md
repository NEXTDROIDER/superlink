# Superlink WebSocket Game Server

Node.js + WebSocket server for two-player Superlink mini-games.

## Deploy

Deploy this folder as a Render Blueprint or create a Node Web Service with:
- Root directory: `game-server`
- Build command: `npm install`
- Start command: `npm start`

Set environment variables:
- `SUPABASE_URL`: the Supabase project URL
- `SUPABASE_ANON_KEY`: the project's public anon/publishable key

The server validates each player's Supabase access token through `/auth/v1/user`. Never put a Supabase service-role key in the client.

After deployment, copy the service URL and use `wss://YOUR-HOST` in the Superlink client.

## Protocol

The client opens a WebSocket and first sends:
```json
{"type":"auth","token":"SUPABASE_ACCESS_TOKEN"}
```

Create a room:
```json
{"type":"create","game":"tictactoe"}
```
Server returns `room_created` with a six-character `code`.

Send that code to the friend in the existing Superlink chat. The friend connects and sends:
```json
{"type":"join","code":"ABC123"}
```

Supported games:
- `tictactoe`: send `{"type":"move","index":0}`; server enforces turns and validates moves.
- `pong`: send `{"type":"paddle","direction":-1}` or `1`; send `0` to stop. The server simulates the ball and scores.

All game state is authoritative on the server. Rooms are temporary and stored in memory; a server restart clears active games. Run a single server instance unless shared storage/pub-sub is added.

## Events

Server events include `authenticated`, `room_created`, `room_joined`, `player_joined`, `game_state`, `game_over`, `player_left`, and `error`.
