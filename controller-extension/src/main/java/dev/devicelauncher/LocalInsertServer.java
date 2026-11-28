package dev.devicelauncher;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.function.Function;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;

import dev.devicelauncher.InsertionTestExtension.InsertionResult;

final class LocalInsertServer implements AutoCloseable {
    static final int PORT = 43187;
    private static final String INSERT_PATH = "/insert/";
    private static final String CLIENT_HEADER = "X-Bitwig-Device-Launcher";
    private static final String POSITION_HEADER = "X-Bitwig-Device-Launcher-Position";
    private static final int MAX_ID_BYTES = 1024;

    private final HttpServer server;
    private final ArrayBlockingQueue<FutureTask<InsertionResult>> pending = new ArrayBlockingQueue<>(1);
    private final Function<DeviceInsertion, InsertionResult> insert;

    LocalInsertServer(int port, Function<DeviceInsertion, InsertionResult> insert) throws IOException {
        this.insert = insert;
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", port), 1);
        server.createContext(INSERT_PATH, this::handleInsert);
        server.start();
    }

    int port() {
        return server.getAddress().getPort();
    }

    // Called from a scheduled controller callback so all Bitwig API calls stay on that thread.
    void processPendingRequest() {
        var request = pending.poll();
        if (request != null) {
            request.run();
        }
    }

    private void handleInsert(HttpExchange exchange) throws IOException {
        try (exchange) {
            if (!"POST".equals(exchange.getRequestMethod())) {
                exchange.getResponseHeaders().set("Allow", "POST");
                respond(exchange, 405, "error method_not_allowed");
                return;
            }
            if (!"1".equals(exchange.getRequestHeaders().getFirst(CLIENT_HEADER))) {
                respond(exchange, 403, "error missing_client_header");
                return;
            }

            DeviceInsertion insertion;
            try {
                insertion = readInsertion(exchange);
            } catch (IllegalArgumentException e) {
                respond(exchange, 400, "error " + e.getMessage());
                return;
            }

            var request = new FutureTask<>(() -> insert.apply(insertion));
            if (!pending.offer(request)) {
                respond(exchange, 503, "error controller_busy");
                return;
            }

            try {
                switch (request.get(2, TimeUnit.SECONDS)) {
                    case RIGHT -> respond(exchange, 202, "accepted result_unverified position=Right");
                    case END -> respond(exchange, 202, "accepted result_unverified position=End");
                    case NO_TRACK -> respond(exchange, 409, "error no_selected_track");
                    case PINNED -> respond(exchange, 409, "error cursor_pinned");
                }
            } catch (TimeoutException e) {
                request.cancel(false);
                respond(exchange, 504, "error controller_timeout result_unknown");
            } catch (ExecutionException e) {
                respond(exchange, 500, "error insertion_request_failed");
            } catch (InterruptedException e) {
                request.cancel(false);
                Thread.currentThread().interrupt();
                respond(exchange, 503, "error controller_interrupted result_unknown");
            } finally {
                pending.remove(request);
            }
        }
    }

    private static DeviceInsertion readInsertion(HttpExchange exchange) throws IOException {
        String format = exchange.getRequestURI().getRawPath().substring(INSERT_PATH.length());
        String position = exchange.getRequestHeaders().getFirst(POSITION_HEADER);
        if (DeviceInsertion.isNativeId(format)) {
            return DeviceInsertion.parse("bitwig-native", format, position);
        }
        byte[] body = exchange.getRequestBody().readNBytes(MAX_ID_BYTES + 1);
        if (body.length > MAX_ID_BYTES) {
            throw new IllegalArgumentException("invalid_device_id");
        }
        try {
            String id = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(body)).toString();
            return DeviceInsertion.parse(format, id, position);
        } catch (CharacterCodingException e) {
            throw new IllegalArgumentException("invalid_device_id", e);
        }
    }

    private static void respond(HttpExchange exchange, int status, String message) throws IOException {
        byte[] body = (message + "\n").getBytes(StandardCharsets.UTF_8);
        exchange.getResponseHeaders().set("Content-Type", "text/plain; charset=utf-8");
        exchange.sendResponseHeaders(status, body.length);
        exchange.getResponseBody().write(body);
    }

    @Override
    public void close() {
        server.stop(0);
    }
}
