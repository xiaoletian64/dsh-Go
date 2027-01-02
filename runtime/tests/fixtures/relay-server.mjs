// A socket can be upgraded before it registers or joins a stream. server.close()
// waits for these connections too, even though no relay route owns them yet.
export function relayShutdown(server) {
  const sockets = new Set();
  server.on('connection', socket => {
    sockets.add(socket);
    socket.once('close', () => sockets.delete(socket));
  });
  let closing;
  return () => closing ??= new Promise(resolve => {
    server.close(resolve);
    for (const socket of sockets) socket.destroy();
  });
}
