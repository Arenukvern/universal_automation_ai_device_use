#!/usr/bin/env python3
"""Minimal MCP stdio client for the uatk serve (pre-registered probe)."""
import json, subprocess, sys, threading, queue, time

class Serve:
    def __init__(self, argv):
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True)
        self.q = queue.Queue()
        self.err = []
        threading.Thread(target=self._reader, daemon=True).start()
        threading.Thread(target=self._errreader, daemon=True).start()
        self.n = 0

    def _reader(self):
        for line in self.p.stdout:
            self.q.put(line)

    def _errreader(self):
        for line in self.p.stderr:
            self.err.append(line.rstrip())

    def call(self, method, params=None, timeout=60):
        self.n += 1
        rid = self.n
        msg = {'jsonrpc': '2.0', 'id': rid, 'method': method}
        if params is not None:
            msg['params'] = params
        self.p.stdin.write(json.dumps(msg) + '\n')
        self.p.stdin.flush()
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                line = self.q.get(timeout=0.5)
            except queue.Empty:
                continue
            try:
                d = json.loads(line)
            except json.JSONDecodeError:
                continue
            if d.get('id') == rid:
                return d
        raise TimeoutError(f'{method} timed out')

    def tool(self, name, arguments=None, timeout=90):
        r = self.call('tools/call', {'name': name,
                                     'arguments': arguments or {}}, timeout)
        if 'result' not in r:
            raise RuntimeError(f'{name}: {r}')
        content = r['result'].get('content') or []
        text = content[0]['text'] if content else '{}'
        try:
            return json.loads(text)
        except json.JSONDecodeError:
            return {'raw': text}

    def initialize(self):
        self.call('initialize', {'protocolVersion': '2025-03-26',
                                 'capabilities': {},
                                 'clientInfo': {'name': 'uatk-pointer-exp',
                                                'version': '0.1.0'}})
        try:
            self.p.stdin.write(json.dumps({'jsonrpc': '2.0',
                                           'method': 'notifications/initialized'}) + '\n')
            self.p.stdin.flush()
        except BrokenPipeError:
            pass

    def close(self):
        try:
            self.p.terminate()
        except ProcessLookupError:
            pass
