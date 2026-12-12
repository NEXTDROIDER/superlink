# Superlink WebSocket Game Server

Node.js + WebSocket server for two-player Superlink mini-games. It does not use Supabase, a database, or account authentication.

## Deploy on Render

Create a Web Service from this repository:
- Root directory: `game-server`
- Build command: `npm install`
- Start command: `npm start`

No secret environment variables are required. Render provides `PORT` automatically.

After deployment, the WebSocket endpoint is `wss://YOUR-HOST/ws`; health check: `https://YOUR-HOST/health`.

## Protocol

Connect to the WebSocket endpoint and identify as a guest:
```json
{"type":"auth","name":"Player"}
```
The server replies with `authenticated` and a temporary guest ID generated for this connection. No password, Supabase token, or API key is used.

Create a room:
```json
{"type":"create","game":"tictactoe"}
```
The server returns `room_created` with a six-character `code`. Send this code to your friend in the Superlink chat.

Join a room:
```json
{"type":"join","code":"ABC123"}
```

Supported games:
- `tictactoe`: send `{"type":"move","index":0}`; server validates turns and moves.
- `pong`: send `{"type":"paddle","direction":-1}`, `0`, or `1`; the server simulates the game.
- `chess`: send `{"type":"board_move","move":"e2e4"}`; the server checks room membership, turn order, and move notation, then broadcasts the move.
- `checkers`: send `{"type":"board_move","move":"a3c5e7"}`; multi-jump paths are relayed as consecutive algebraic squares.

Other messages: `{"type":"leave"}` and `{"type":"ping"}`.

## Limitations

- Guest IDs are temporary and are not tied to Superlink accounts.
- Anyone who obtains a room code can attempt to join until the room is full or expires. Share codes privately.
- Rooms are stored in memory and disappear when the server restarts.
- Run one server instance; multiple instances need shared storage/pub-sub.
- This server handles the multiplayer protocol. The Superlink HTML game client must connect to it and implement the guest handshake, room creation/joining, and game-state rendering.
