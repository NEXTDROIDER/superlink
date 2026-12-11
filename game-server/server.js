"use strict";

const http = require("node:http");
const crypto = require("node:crypto");
const { WebSocketServer, WebSocket } = require("ws");

const PORT = Number(process.env.PORT || 10000);
const SUPABASE_URL = String(process.env.SUPABASE_URL || "").replace(/\/$/, "");
const SUPABASE_ANON_KEY = process.env.SUPABASE_ANON_KEY || "";
const MAX_ROOMS = 500;
const ROOM_TTL_MS = 20 * 60 * 1000;
const MAX_MESSAGE_BYTES = 8 * 1024;
const rooms = new Map();
const sockets = new Set();

const server = http.createServer((req, res) => {
  if (req.url === "/health") {
    res.writeHead(200, { "content-type": "application/json" });
    return res.end(JSON.stringify({ ok: true, service: "superlink-game-server", rooms: rooms.size }));
  }
  res.writeHead(404);
  res.end("Not found");
});

const wss = new WebSocketServer({
  noServer: true,
  maxPayload: MAX_MESSAGE_BYTES,
  perMessageDeflate: false
});

server.on("upgrade", (req, socket, head) => {
  if (req.url !== "/ws") {
    socket.write("HTTP/1.1 404 Not Found\r\n\r\n");
    return socket.destroy();
  }
  wss.handleUpgrade(req, socket, head, ws => wss.emit("connection", ws, req));
});

function send(ws, type, data = {}) {
  if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type, ...data }));
}

function fail(ws, code, message) {
  send(ws, "error", { code, message });
}

function roomCode() {
  const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  let code;
  do {
    code = Array.from(crypto.randomBytes(6), b => alphabet[b % alphabet.length]).join("");
  } while (rooms.has(code));
  return code;
}

async function verifyToken(token) {
  if (!SUPABASE_URL || !SUPABASE_ANON_KEY) {
    throw new Error("На сервере не настроены SUPABASE_URL и SUPABASE_ANON_KEY");
  }
  if (typeof token !== "string" || token.length < 20 || token.length > 8192) {
    throw new Error("Некорректный токен авторизации");
  }
  const response = await fetch(SUPABASE_URL + "/auth/v1/user", {
    headers: {
      apikey: SUPABASE_ANON_KEY,
      Authorization: "Bearer " + token
    },
    signal: AbortSignal.timeout(8000)
  });
  if (!response.ok) throw new Error("Токен Supabase недействителен или истёк");
  const user = await response.json();
  if (!user || typeof user.id !== "string") throw new Error("Не удалось определить пользователя");
  return { id: user.id, name: String(user.user_metadata?.username || user.user_metadata?.name || user.email || "Игрок").slice(0, 40) };
}

function freshTtt() {
  return { board: Array(9).fill(null), turn: 0, winner: null, draw: false };
}

function freshPong() {
  return {
    ball: { x: 400, y: 250, vx: Math.random() > 0.5 ? 4 : -4, vy: 2.5 },
    paddles: [210, 210],
    directions: [0, 0],
    scores: [0, 0],
    running: true
  };
}

function publicState(room) {
  return {
    game: room.game,
    code: room.code,
    players: room.players.map((p, i) => p ? { slot: i, name: p.name, connected: !!p.ws && p.ws.readyState === WebSocket.OPEN } : null),
    state: room.state
  };
}

function broadcast(room, type = "game_state") {
  const payload = { type, ...publicState(room) };
  for (const player of room.players) if (player?.ws) send(player.ws, type, payload);
}

function attachToRoom(ws, room, slot) {
  room.players[slot] = { id: ws.user.id, name: ws.user.name, ws };
  ws.room = room;
  ws.slot = slot;
}

function createRoom(ws, game) {
  if (!["tictactoe", "pong"].includes(game)) return fail(ws, "BAD_GAME", "Эта игра пока не поддерживается сервером");
  if (rooms.size >= MAX_ROOMS) return fail(ws, "BUSY", "Сервер сейчас занят");
  if (ws.room) return fail(ws, "IN_ROOM", "Вы уже находитесь в комнате");
  const code = roomCode();
  const room = {
    code, game, createdAt: Date.now(), updatedAt: Date.now(),
    players: [null, null],
    state: game === "tictactoe" ? freshTtt() : freshPong()
  };
  rooms.set(code, room);
  attachToRoom(ws, room, 0);
  send(ws, "room_created", { code, slot: 0, game, state: publicState(room).state });
}

function joinRoom(ws, code) {
  const room = rooms.get(String(code || "").toUpperCase());
  if (!room) return fail(ws, "ROOM_NOT_FOUND", "Комната не найдена или срок приглашения истёк");
  if (ws.room) return fail(ws, "IN_ROOM", "Вы уже находитесь в комнате");
  if (room.players.some(p => p?.id === ws.user.id)) return fail(ws, "SAME_PLAYER", "Нельзя играть самому с собой в режиме друга");
  const slot = room.players.findIndex(p => !p);
  if (slot < 0) return fail(ws, "ROOM_FULL", "В комнате уже два игрока");
  attachToRoom(ws, room, slot);
  room.updatedAt = Date.now();
  send(ws, "room_joined", { code: room.code, slot, game: room.game, state: publicState(room).state });
  broadcast(room, "player_joined");
  if (room.game === "pong") {
    room.state.running = true;
    startPong(room);
  }
}

function playTtt(ws, index) {
  const room = ws.room;
  if (!room || room.game !== "tictactoe") return fail(ws, "NO_GAME", "Сейчас не идёт игра в крестики-нолики");
  const state = room.state;
  if (room.players.length !== 2 || !room.players[0] || !room.players[1]) return fail(ws, "WAITING", "Ожидаем второго игрока");
  if (state.winner !== null || state.draw) return fail(ws, "FINISHED", "Партия уже завершена");
  if (state.turn !== ws.slot) return fail(ws, "NOT_YOUR_TURN", "Сейчас ход другого игрока");
  if (!Number.isInteger(index) || index < 0 || index > 8 || state.board[index] !== null) return fail(ws, "BAD_MOVE", "Этот ход недоступен");
  state.board[index] = ws.slot === 0 ? "X" : "O";
  const lines = [[0,1,2],[3,4,5],[6,7,8],[0,3,6],[1,4,7],[2,5,8],[0,4,8],[2,4,6]];
  const won = lines.some(([a,b,c]) => state.board[a] && state.board[a] === state.board[b] && state.board[b] === state.board[c]);
  if (won) state.winner = ws.slot;
  else if (state.board.every(Boolean)) state.draw = true;
  else state.turn = 1 - state.turn;
  room.updatedAt = Date.now();
  broadcast(room, won || state.draw ? "game_over" : "game_state");
}

function pongInput(ws, direction) {
  const room = ws.room;
  if (!room || room.game !== "pong") return fail(ws, "NO_GAME", "Сейчас не идёт Pong");
  if (![-1, 0, 1].includes(direction)) return fail(ws, "BAD_INPUT", "Некорректное направление");
  room.state.directions[ws.slot] = direction;
  room.updatedAt = Date.now();
}

function startPong(room) {
  if (room.timer) return;
  room.timer = setInterval(() => {
    if (!rooms.has(room.code) || !room.players[0] || !room.players[1]) return;
    const s = room.state;
    if (!s.running) return;
    for (let i = 0; i < 2; i++) s.paddles[i] = Math.max(0, Math.min(420, s.paddles[i] + s.directions[i] * 7));
    s.ball.x += s.ball.vx;
    s.ball.y += s.ball.vy;
    if (s.ball.y <= 8 || s.ball.y >= 492) s.ball.vy *= -1;
    if (s.ball.x <= 34 && s.ball.x >= 18 && s.ball.y >= s.paddles[0] && s.ball.y <= s.paddles[0] + 80) s.ball.vx = Math.abs(s.ball.vx) * 1.03;
    if (s.ball.x >= 766 && s.ball.x <= 782 && s.ball.y >= s.paddles[1] && s.ball.y <= s.paddles[1] + 80) s.ball.vx = -Math.abs(s.ball.vx) * 1.03;
    if (s.ball.x < 0 || s.ball.x > 800) {
      const scorer = s.ball.x > 800 ? 0 : 1;
      s.scores[scorer]++;
      if (s.scores[scorer] >= 5) {
        s.running = false;
        broadcast(room, "game_over");
        return;
      }
      s.ball = { x: 400, y: 250, vx: scorer === 0 ? 4 : -4, vy: Math.random() * 4 - 2 };
    }
    if (Date.now() - room.lastPongBroadcast > 50) {
      room.lastPongBroadcast = Date.now();
      broadcast(room);
    }
  }, 1000 / 30);
}

function leaveRoom(ws) {
  const room = ws.room;
  if (!room) return;
  const slot = ws.slot;
  if (room.players[slot]?.ws === ws) room.players[slot] = null;
  ws.room = null;
  ws.slot = null;
  room.updatedAt = Date.now();
  broadcast(room, "player_left");
  if (room.timer) { clearInterval(room.timer); room.timer = null; }
  if (room.players.every(p => !p)) rooms.delete(room.code);
}

function handle(ws, msg) {
  if (!ws.user) {
    if (msg.type !== "auth") return fail(ws, "AUTH_REQUIRED", "Сначала нужна авторизация");
    verifyToken(msg.token).then(user => {
      if (ws.readyState !== WebSocket.OPEN) return;
      ws.user = user;
      send(ws, "authenticated", { user: { id: user.id, name: user.name } });
    }).catch(error => fail(ws, "AUTH_FAILED", error.message));
    return;
  }
  switch (msg.type) {
    case "create": return createRoom(ws, msg.game);
    case "join": return joinRoom(ws, msg.code);
    case "move": return playTtt(ws, msg.index);
    case "paddle": return pongInput(ws, msg.direction);
    case "leave": leaveRoom(ws); return send(ws, "left");
    case "ping": return send(ws, "pong", { at: Date.now() });
    default: return fail(ws, "UNKNOWN_EVENT", "Неизвестная команда");
  }
}

wss.on("connection", ws => {
  ws.isAlive = true;
  ws.user = null;
  ws.room = null;
  ws.lastMessages = [];
  sockets.add(ws);
  ws.on("pong", () => { ws.isAlive = true; });
  ws.on("message", raw => {
    const now = Date.now();
    ws.lastMessages = ws.lastMessages.filter(t => now - t < 1000);
    if (ws.lastMessages.length >= 25) return fail(ws, "RATE_LIMIT", "Слишком много сообщений");
    ws.lastMessages.push(now);
    let msg;
    try { msg = JSON.parse(raw.toString()); } catch { return fail(ws, "BAD_JSON", "Некорректный JSON"); }
    if (!msg || typeof msg.type !== "string") return fail(ws, "BAD_MESSAGE", "Неизвестный формат сообщения");
    handle(ws, msg);
  });
  ws.on("close", () => { leaveRoom(ws); sockets.delete(ws); });
  ws.on("error", () => { leaveRoom(ws); sockets.delete(ws); });
});

const heartbeat = setInterval(() => {
  for (const ws of sockets) {
    if (!ws.isAlive) { ws.terminate(); continue; }
    ws.isAlive = false;
    ws.ping();
  }
}, 30000);

const cleanup = setInterval(() => {
  const now = Date.now();
  for (const room of rooms.values()) {
    if (now - room.updatedAt > ROOM_TTL_MS) {
      if (room.timer) clearInterval(room.timer);
      for (const p of room.players) if (p?.ws) send(p.ws, "error", { code: "ROOM_EXPIRED", message: "Комната закрыта по тайм-ауту" });
      rooms.delete(room.code);
    }
  }
}, 60000);

server.listen(PORT, "0.0.0.0", () => {
  console.log("Superlink Game Server listening on " + PORT);
});

function shutdown() {
  clearInterval(heartbeat);
  clearInterval(cleanup);
  for (const room of rooms.values()) if (room.timer) clearInterval(room.timer);
  for (const ws of sockets) ws.close(1001, "Server shutdown");
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 5000).unref();
}
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
