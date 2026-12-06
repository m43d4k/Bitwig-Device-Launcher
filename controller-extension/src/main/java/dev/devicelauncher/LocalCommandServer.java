package dev.devicelauncher;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.function.BiFunction;
import java.util.function.Consumer;
import java.util.function.Function;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;

import dev.devicelauncher.InsertionTestExtension.InsertionResult;
import dev.devicelauncher.VerifiedInsertion.Failure;
import dev.devicelauncher.VerifiedInsertion.Report;
import dev.devicelauncher.VerifiedInsertion.Step;

final class LocalCommandServer implements AutoCloseable {
    static final int PORT = 43187;
    private static final String INSERT_PATH = "/insert/";
    private static final String INSERT_VERIFIED_PATH = "/insert-verified/";
    private static final String INSERT_COLLAPSED_PATH = "/insert-collapsed/";
    private static final String INSERT_BATCH_PATH = "/insert-batch";
    private static final String SET_MASTER_PATH = "/device/set/master";
    private static final String TOGGLE_MASTER_PATH = "/device/toggle/master";
    private static final String CHAIN_PATH = "/device/chain";
    private static final String TOGGLE_DEVICE_SECTION_PATH = "/device/section/toggle";
    private static final String TOGGLE_SENDS_RETURNS_PATH = "/mixer/sends-returns/toggle";
    private static final String CLIENT_HEADER = "X-Bitwig-Device-Launcher";
    private static final String POSITION_HEADER = "X-Bitwig-Device-Launcher-Position";
    private static final String ENABLED_HEADER = "X-Bitwig-Device-Launcher-Enabled";
    private static final String WINDOW_HEADER = "X-Bitwig-Device-Launcher-Window";
    private static final String CHAIN_WAIT_HEADER = "X-Bitwig-Device-Launcher-Chain-Wait-Ms";
    private static final String INSERTION_DIAGNOSTICS_REQUEST = "X-Bitwig-Device-Launcher-Insertion-Diagnostics";
    private static final String INSERTION_DIAGNOSTIC_HEADER = "X-Bitwig-Device-Launcher-Insertion-Diagnostic";
    private static final int MAX_BODY_BYTES = 1024;
    private static final int MAX_BATCH_BYTES = VerifiedInsertion.BANK_SIZE * (MAX_BODY_BYTES + 18);

    private record Reply(int status, String message, long waitingMillis, Failure insertionFailure) {
        Reply(int status, String message) {
            this(status, message, 0);
        }

        Reply(int status, String message, long waitingMillis) {
            this(status, message, waitingMillis, null);
        }
    }

    @FunctionalInterface
    private interface RequestReader {
        Callable<CompletableFuture<Reply>> read(HttpExchange exchange) throws IOException;
    }

    private record Route(
        RequestReader reader, long dispatchTimeoutMillis, long replyTimeoutMillis, String exceptionMessage
    ) {
        static Route immediate(RequestReader read, String exceptionMessage) {
            return new Route(read, 2_000, 0, exceptionMessage);
        }

        static Route master(RequestReader read, String exceptionMessage) {
            return new Route(read, 2_000, 1_500, exceptionMessage);
        }
    }

    private final HttpServer server;
    private final ArrayBlockingQueue<FutureTask<CompletableFuture<Reply>>> pending = new ArrayBlockingQueue<>(1);
    private final Function<DeviceInsertion, InsertionResult> insert;
    private final BiFunction<DeviceInsertion, Boolean, CompletableFuture<Report>> insertVerified;
    private final Function<List<Step>, CompletableFuture<Report>> insertBatch;
    private final Function<DeviceSet, CompletableFuture<MasterDeviceControl.Result>> set;
    private final Function<String, CompletableFuture<MasterDeviceControl.Result>> toggle;
    private final ChainControl chain;
    private final MixViewControl mixView;
    private final Consumer<Runnable> scheduleOnController;
    private volatile boolean closed;

    LocalCommandServer(
        int port, Function<DeviceInsertion, InsertionResult> insert,
        BiFunction<DeviceInsertion, Boolean, CompletableFuture<Report>> insertVerified,
        Function<List<Step>, CompletableFuture<Report>> insertBatch,
        Function<DeviceSet, CompletableFuture<MasterDeviceControl.Result>> set,
        Function<String, CompletableFuture<MasterDeviceControl.Result>> toggle,
        ChainControl chain, MixViewControl mixView, Consumer<Runnable> scheduleOnController
    ) throws IOException {
        this.insert = insert;
        this.insertVerified = insertVerified;
        this.insertBatch = insertBatch;
        this.set = set;
        this.toggle = toggle;
        this.chain = chain;
        this.mixView = mixView;
        this.scheduleOnController = scheduleOnController;
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", port), 1);
        server.createContext(INSERT_PATH, this::handleCommand);
        server.createContext(INSERT_VERIFIED_PATH, this::handleCommand);
        server.createContext(INSERT_COLLAPSED_PATH, this::handleCommand);
        server.createContext(INSERT_BATCH_PATH, this::handleCommand);
        server.createContext(SET_MASTER_PATH, this::handleCommand);
        server.createContext(TOGGLE_MASTER_PATH, this::handleCommand);
        server.createContext(CHAIN_PATH, this::handleCommand);
        server.createContext(TOGGLE_DEVICE_SECTION_PATH, this::handleCommand);
        server.createContext(TOGGLE_SENDS_RETURNS_PATH, this::handleCommand);
        server.start();
    }

    int port() {
        return server.getAddress().getPort();
    }

    private void handleCommand(HttpExchange exchange) throws IOException {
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

            Route route = routeFor(exchange.getRequestURI().getRawPath());
            if (route == null) {
                respond(exchange, 404, "error unknown_command");
                return;
            }
            Callable<CompletableFuture<Reply>> action;
            try {
                action = route.reader().read(exchange);
            } catch (IllegalArgumentException e) {
                String count = INSERT_BATCH_PATH.equals(exchange.getRequestURI().getRawPath())
                    ? " confirmed_insertions=0" : "";
                respond(exchange, 400, "error " + e.getMessage() + count);
                return;
            }
            dispatch(exchange, route, action);
        }
    }

    private Route routeFor(String path) {
        if (path.startsWith(INSERT_PATH)) {
            return Route.immediate(exchange -> {
                DeviceInsertion command = readInsertion(exchange, INSERT_PATH);
                return () -> CompletableFuture.completedFuture(insertionReply(insert.apply(command)));
            }, "error insertion_request_failed");
        }
        boolean collapse = path.startsWith(INSERT_COLLAPSED_PATH);
        if (collapse || path.startsWith(INSERT_VERIFIED_PATH)) {
            return new Route(exchange -> {
                DeviceInsertion command = readInsertion(exchange, collapse ? INSERT_COLLAPSED_PATH : INSERT_VERIFIED_PATH);
                return () -> insertVerified.apply(command, collapse).thenApply(LocalCommandServer::verifiedReply);
            }, 1_000, 3_500, "error verified_insertion_failed result_unknown");
        }
        return switch (path) {
            case INSERT_BATCH_PATH -> new Route(exchange -> {
                List<Step> steps = readInsertionBatch(exchange);
                return () -> insertBatch.apply(steps).thenApply(LocalCommandServer::batchReply);
            }, 1_000, VerifiedInsertion.BANK_SIZE * VerifiedInsertion.MAX_STEP_MILLIS + 3_000,
                "error verified_insertion_failed result_unknown");
            case CHAIN_PATH -> chainRoute(ChainControl.Command.ADVANCE);
            case CHAIN_PATH + "/cancel" -> chainRoute(ChainControl.Command.CANCEL);
            case CHAIN_PATH + "/status" -> chainRoute(ChainControl.Command.STATUS);
            case TOGGLE_DEVICE_SECTION_PATH -> mixViewToggleRoute(mixView::toggleDeviceSection, "device_section");
            case TOGGLE_SENDS_RETURNS_PATH -> mixViewToggleRoute(mixView::toggleSendsAndReturns, "sends_returns");
            case SET_MASTER_PATH -> Route.master(exchange -> {
                var headers = exchange.getRequestHeaders();
                DeviceSet command = DeviceSet.parse(readBody(exchange, "invalid_device_name"),
                    headers.getFirst(ENABLED_HEADER), headers.getFirst(WINDOW_HEADER));
                return () -> set.apply(command).thenApply(LocalCommandServer::deviceReply);
            }, "error device_set_failed result_unknown");
            case TOGGLE_MASTER_PATH -> Route.master(exchange -> {
                var headers = exchange.getRequestHeaders();
                if (headers.containsKey(ENABLED_HEADER) || headers.containsKey(WINDOW_HEADER)) {
                    throw new IllegalArgumentException("unexpected_device_state");
                }
                String name = readBody(exchange, "invalid_device_name");
                DeviceSet.validateName(name);
                return () -> toggle.apply(name).thenApply(LocalCommandServer::deviceReply);
            }, "error device_toggle_failed result_unknown");
            default -> null;
        };
    }

    private static Route mixViewToggleRoute(Runnable toggle, String section) {
        String bodyError = "unexpected_" + section + "_body";
        return Route.immediate(exchange -> {
            if (!readBody(exchange, bodyError).isEmpty()) {
                throw new IllegalArgumentException(bodyError);
            }
            return () -> {
                toggle.run();
                return CompletableFuture.completedFuture(new Reply(202, "accepted result_unverified"));
            };
        }, "error " + section + "_toggle_failed result_unknown");
    }

    private Route chainRoute(ChainControl.Command command) {
        return new Route(exchange -> {
            if (!readBody(exchange, "unexpected_chain_body").isEmpty()) {
                throw new IllegalArgumentException("unexpected_chain_body");
            }
            return () -> chain.request(command)
                .thenApply(reply -> new Reply(reply.status(), reply.message(), reply.waitingMillis()));
        }, 1_000, 3_500, "error chain_command_failed result_unknown");
    }

    private void dispatch(HttpExchange exchange, Route route, Callable<CompletableFuture<Reply>> action)
        throws IOException {
        var request = new FutureTask<>(action);
        if (!pending.offer(request)) {
            String count = INSERT_BATCH_PATH.equals(exchange.getRequestURI().getRawPath())
                ? " confirmed_insertions=0" : "";
            respond(exchange, 503, "error controller_busy" + count);
            return;
        }

        try {
            try {
                scheduleOnController.accept(() -> {
                    if (!closed && pending.remove(request)) {
                        request.run();
                    }
                });
            } catch (RuntimeException e) {
                request.cancel(false);
                respond(exchange, 503, "error controller_dispatch_failed result_unknown");
                return;
            }

            CompletableFuture<Reply> response = request.get(route.dispatchTimeoutMillis(), TimeUnit.MILLISECONDS);
            Reply reply = response.get(route.replyTimeoutMillis(), TimeUnit.MILLISECONDS);
            if (reply.waitingMillis() > 0) {
                exchange.getResponseHeaders().set(CHAIN_WAIT_HEADER, Long.toString(reply.waitingMillis()));
            }
            if (reply.insertionFailure() != null
                && "1".equals(exchange.getRequestHeaders().getFirst(INSERTION_DIAGNOSTICS_REQUEST))) {
                Failure failure = reply.insertionFailure();
                exchange.getResponseHeaders().set(INSERTION_DIAGNOSTIC_HEADER,
                    "stage=" + failure.stage() + " reason=" + failure.reason()
                        + " request_sent=" + (failure.requested() ? "yes" : "no")
                        + " confirmed_insertions=" + failure.confirmed());
            }
            respond(exchange, reply.status(), reply.message());
        } catch (TimeoutException e) {
            request.cancel(false);
            respond(exchange, 504, "error controller_timeout result_unknown");
        } catch (ExecutionException e) {
            respond(exchange, 500, route.exceptionMessage());
        } catch (InterruptedException e) {
            request.cancel(false);
            Thread.currentThread().interrupt();
            respond(exchange, 503, "error controller_interrupted result_unknown");
        } finally {
            pending.remove(request);
        }
    }

    private static Reply insertionReply(InsertionResult result) {
        return switch (result) {
            case RIGHT -> new Reply(202, "accepted result_unverified position=Right");
            case END -> new Reply(202, "accepted result_unverified position=End");
            case RIGHT_INSERTED -> new Reply(202, "accepted inserted position=Right");
            case END_INSERTED -> new Reply(202, "accepted inserted position=End");
            case RIGHT_COLLAPSED -> new Reply(202, "accepted collapsed position=Right");
            case END_COLLAPSED -> new Reply(202, "accepted collapsed position=End");
            case NO_TRACK -> new Reply(409, "error no_selected_track");
            case PINNED -> new Reply(409, "error cursor_pinned");
            case TARGET_UNAVAILABLE -> new Reply(409, "error insertion_target_unavailable");
            case CHAIN_TOO_LARGE -> new Reply(409, "error insertion_chain_too_large");
            case INSERTION_UNVERIFIED -> new Reply(409, "error insertion_unverified result_unknown");
            case COLLAPSE_UNVERIFIED -> new Reply(409, "error collapse_unverified inserted");
            case WINDOW_HIDE_UNVERIFIED -> new Reply(409, "error window_hide_unverified inserted");
            case BUSY -> new Reply(503, "error controller_busy");
        };
    }

    private static Reply verifiedReply(Report report) {
        Reply reply = insertionReply(report.results().getFirst());
        return new Reply(reply.status(), reply.message(), 0, report.failure());
    }

    private static Reply batchReply(Report report) {
        List<InsertionResult> results = report.results();
        var messages = new ArrayList<String>(results.size());
        int confirmed = 0;
        for (InsertionResult result : results) {
            Reply reply = insertionReply(result);
            if (reply.status() != 202) {
                if (result == InsertionResult.COLLAPSE_UNVERIFIED || result == InsertionResult.WINDOW_HIDE_UNVERIFIED) {
                    confirmed++;
                }
                messages.add(reply.message() + " confirmed_insertions=" + confirmed);
                return new Reply(reply.status(), String.join("\n", messages), 0, report.failure());
            }
            confirmed++;
            messages.add(reply.message());
        }
        return new Reply(202, String.join("\n", messages));
    }

    private static Reply deviceReply(MasterDeviceControl.Result result) {
        return switch (result) {
            case ACCEPTED -> new Reply(202, "accepted result_unverified");
            case NOT_FOUND -> new Reply(409, "error device_not_found");
            case AMBIGUOUS -> new Reply(409, "error ambiguous_device_name");
            case CHAIN_UNAVAILABLE -> new Reply(503, "error master_chain_unavailable");
            case CHAIN_TOO_LARGE -> new Reply(409, "error master_chain_too_large");
            case BUSY -> new Reply(503, "error controller_busy");
        };
    }

    private static DeviceInsertion readInsertion(HttpExchange exchange, String prefix) throws IOException {
        String format = exchange.getRequestURI().getRawPath().substring(prefix.length());
        String position = exchange.getRequestHeaders().getFirst(POSITION_HEADER);
        if (DeviceInsertion.isNativeId(format)) {
            return DeviceInsertion.parse("bitwig-native", format, position);
        }
        return DeviceInsertion.parse(format, readBody(exchange, "invalid_device_id"), position);
    }

    private static List<Step> readInsertionBatch(HttpExchange exchange) throws IOException {
        String invalid = "invalid_insertion_batch";
        String position = exchange.getRequestHeaders().getFirst(POSITION_HEADER);
        String[] rows = readBody(exchange, invalid, MAX_BATCH_BYTES).split("\n", -1);
        if (rows.length > VerifiedInsertion.BANK_SIZE) {
            throw new IllegalArgumentException("insertion_chain_too_large");
        }
        var steps = new ArrayList<Step>(rows.length);
        for (int index = 0; index < rows.length; index++) {
            try {
                String[] fields = rows[index].split("\t", -1);
                if (fields.length != 3 || fields[2].getBytes(StandardCharsets.UTF_8).length > MAX_BODY_BYTES) {
                    throw new IllegalArgumentException(invalid);
                }
                String flags = fields[1];
                if (!flags.isEmpty() && !flags.equals("c") && !flags.equals("h") && !flags.equals("ch")) {
                    throw new IllegalArgumentException(invalid);
                }
                var request = DeviceInsertion.parse(fields[0], fields[2], position);
                if (fields[0].equals("bitwig-preset") && !Files.isRegularFile(Path.of(fields[2]))) {
                    throw new IllegalArgumentException("preset_unavailable");
                }
                steps.add(new Step(request, flags.contains("c"), flags.contains("h")));
            } catch (IllegalArgumentException e) {
                throw new IllegalArgumentException(e.getMessage() + " item=" + (index + 1), e);
            }
        }
        return List.copyOf(steps);
    }

    private static String readBody(HttpExchange exchange, String invalidBodyError) throws IOException {
        return readBody(exchange, invalidBodyError, MAX_BODY_BYTES);
    }

    private static String readBody(HttpExchange exchange, String invalidBodyError, int maxBytes) throws IOException {
        byte[] body = exchange.getRequestBody().readNBytes(maxBytes + 1);
        if (body.length > maxBytes) {
            throw new IllegalArgumentException(invalidBodyError);
        }
        try {
            return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(body)).toString();
        } catch (CharacterCodingException e) {
            throw new IllegalArgumentException(invalidBodyError, e);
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
        closed = true;
        server.stop(0);
    }
}
