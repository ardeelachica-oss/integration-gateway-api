// Stand-in for the API Orchestrator: returns exactly what the gateway forwarded.
// No dependencies, Node 22 built-ins only.
const http = require('node:http');

const port = Number(process.env.PORT || 8089);

http
  .createServer((req, res) => {
    let body = '';
    req.on('data', (chunk) => (body += chunk));
    req.on('end', () => {
      const url = new URL(req.url, 'http://echo-stub');
      const reply = {
        service: 'echo-stub',
        method: req.method,
        path: url.pathname,
        query: Object.fromEntries(url.searchParams),
        headers: req.headers,
        body,
      };
      console.log(`${req.method} ${req.url} x-request-id=${req.headers['x-request-id'] || '-'}`);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(reply));
    });
  })
  .listen(port, () => console.log(`echo-stub listening on ${port}`));
