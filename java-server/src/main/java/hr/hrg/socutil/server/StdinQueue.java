/*
 * SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
 * Copyright (c) 2026 Davor Hrg
 */
package hr.hrg.socutil.server;

import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayDeque;
import java.util.Deque;

/**
 * A bounded in-memory stdin fed by the control thread, exposed to the handler as an
 * {@link InputStream}. Closing the input wakes a blocked reader with EOF.
 */
final class StdinQueue extends InputStream {
    private static final int MAX_QUEUED = Frames.MAX_PAYLOAD;

    private final Deque<byte[]> chunks = new ArrayDeque<>();
    private int offset;
    private int queued;
    private boolean eof;
    private boolean closed;

    synchronized void push(byte[] bytes) throws ProtocolException {
        if (eof || closed) {
            return;
        }
        if (bytes.length == 0) {
            return;
        }
        if (queued + bytes.length > MAX_QUEUED) {
            throw new ProtocolException("invalid binary frame: stdin queue is full");
        }
        chunks.addLast(bytes.clone());
        queued += bytes.length;
        notifyAll();
    }

    synchronized void closeInput() {
        eof = true;
        notifyAll();
    }

    synchronized void shutdown() {
        closed = true;
        eof = true;
        chunks.clear();
        queued = 0;
        notifyAll();
    }

    @Override
    public synchronized int read() throws IOException {
        byte[] one = new byte[1];
        int count = read(one, 0, 1);
        return count < 0 ? -1 : one[0] & 0xff;
    }

    @Override
    public synchronized int read(byte[] target, int targetOffset, int length) throws IOException {
        if (length == 0) {
            return 0;
        }
        while (queued == 0 && !eof) {
            try {
                wait();
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                throw new IOException("interrupted while reading stdin", interrupted);
            }
        }
        if (queued == 0) {
            return -1;
        }

        int copied = 0;
        while (copied < length && !chunks.isEmpty()) {
            byte[] head = chunks.peekFirst();
            int take = Math.min(length - copied, head.length - offset);
            System.arraycopy(head, offset, target, targetOffset + copied, take);
            copied += take;
            offset += take;
            queued -= take;
            if (offset == head.length) {
                chunks.removeFirst();
                offset = 0;
            }
        }
        if (copied == 0) {
            return -1;
        }
        return copied;
    }

    @Override
    public synchronized int available() {
        return queued;
    }
}
