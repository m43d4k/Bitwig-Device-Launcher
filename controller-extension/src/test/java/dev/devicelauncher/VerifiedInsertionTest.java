package dev.devicelauncher;

import java.io.IOException;
import java.lang.reflect.InvocationHandler;
import java.lang.reflect.Proxy;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;

import com.bitwig.extension.controller.api.BooleanValue;
import com.bitwig.extension.controller.api.ControllerHost;
import com.bitwig.extension.controller.api.CursorTrack;
import com.bitwig.extension.controller.api.Device;
import com.bitwig.extension.controller.api.DeviceBank;
import com.bitwig.extension.controller.api.EnumValue;
import com.bitwig.extension.controller.api.InsertionPoint;
import com.bitwig.extension.controller.api.IntegerValue;
import com.bitwig.extension.controller.api.PinnableCursorDevice;
import com.bitwig.extension.controller.api.SettableBooleanValue;
import com.bitwig.extension.controller.api.StringValue;

import dev.devicelauncher.InsertionTestExtension.InsertionResult;
import dev.devicelauncher.VerifiedInsertion.Step;

public final class VerifiedInsertionTest {
    public static void main(String[] args) throws Exception {
        orderedRight(false);
        orderedRight(true);
        repeatedCollapsedRight();
        rightWithStaleCursorPosition();
        orderedEnd();
        collapsedSingle();
        singleInsertionReplies();
        stopsAtFailure(InsertionResult.INSERTION_UNVERIFIED, "", "insertion_unverified result_unknown", 1);
        stopsAtFailure(InsertionResult.COLLAPSE_UNVERIFIED, "c", "collapse_unverified inserted", 2);
        stopsAtFailure(InsertionResult.WINDOW_HIDE_UNVERIFIED, "h", "window_hide_unverified inserted", 2);
        rejectsBatchBeforeDispatch();
    }

    private static void orderedRight(boolean hideWindow) throws InterruptedException {
        var fixture = new Fixture();
        var reply = fixture.insertion.insertBatch(List.of(step("A", false, hideWindow),
            step("B", false, false)), true);
        fixture.finish(reply);
        check(fixture.names().equals(List.of("X", "A", "B", "Y")), "order to the right");
        check(fixture.devices.get(1).open != hideWindow && fixture.devices.get(2).open, "only A's window");
        check(!hideWindow || fixture.windowClosedBeforeB, "A's window was still open when B was inserted");
        check(reply.join().equals(List.of(InsertionResult.RIGHT_INSERTED, InsertionResult.RIGHT_INSERTED)),
            "right results");
    }

    private static void orderedEnd() throws InterruptedException {
        var fixture = new Fixture();
        var reply = fixture.insertion.insertBatch(List.of(step("A", false, false), step("B", false, false)), false);
        fixture.finish(reply);
        check(fixture.names().equals(List.of("X", "Y", "A", "B")), "append in order");
    }

    private static void repeatedCollapsedRight() throws InterruptedException {
        var fixture = new Fixture();
        var leftAnchor = new Slot("A");
        var rightAnchor = new Slot("A");
        fixture.devices.clear();
        fixture.devices.addAll(List.of(leftAnchor, new Slot("X"), rightAnchor, new Slot("Y")));
        fixture.selected = 2;
        var first = fixture.insertion.insert(step("A", true, false).request(), true, true);
        fixture.finish(first);
        check(first.join() == InsertionResult.RIGHT_COLLAPSED, "first right insertion must succeed");
        check(fixture.names().equals(List.of("A", "X", "A", "A", "Y")), "insert after the right A");
        var firstAdded = fixture.devices.get(3);
        check(fixture.devices.get(2) == rightAnchor && !firstAdded.expanded, "keep the selected A and fold the addition");

        fixture.siblingBankExistsAfterDetach = true;
        fixture.selected = 0;
        var second = fixture.insertion.insert(step("A", true, false).request(), true, true);
        fixture.finish(second);
        check(second.join() == InsertionResult.RIGHT_COLLAPSED, "second right insertion returned " + second.join());
        check(fixture.names().equals(List.of("A", "A", "X", "A", "A", "Y")), "insert after the left A");
        check(fixture.devices.get(0) == leftAnchor && fixture.devices.get(3) == rightAnchor
            && fixture.devices.get(4) == firstAdded && !fixture.devices.get(1).expanded, "preserve both A anchors");

        fixture.selected = 5;
        var third = fixture.insertion.insert(step("B", true, false).request(), true, true);
        fixture.finish(third);
        check(third.join() == InsertionResult.RIGHT_COLLAPSED, "third right insertion returned " + third.join());
        check(fixture.names().equals(List.of("A", "A", "X", "A", "A", "Y", "B")), "insert a different device after Y");
    }

    private static void rightWithStaleCursorPosition() throws InterruptedException {
        var fixture = new Fixture();
        fixture.selected = 1;
        fixture.staleCursorPosition = true;
        var reply = fixture.insertion.insert(step("A", false, false).request(), true, false);
        fixture.selected = 0;
        fixture.finish(reply);
        check(reply.join() == InsertionResult.RIGHT_INSERTED, "right insertion with stale position returned " + reply.join());
        check(fixture.names().equals(List.of("X", "Y", "A")) && fixture.devices.get(2).expanded,
            "use the original selection and preserve its new neighbor's display state");
    }

    private static void collapsedSingle() throws InterruptedException {
        var fixture = new Fixture();
        var reply = fixture.insertion.insert(step("A", true, false).request(), false, true);
        check(!reply.isDone(), "a collapse request waits for verification");
        fixture.tasks.removeFirst().run();
        check(!fixture.devices.getLast().expanded && !reply.isDone(), "collapse success waits for readback");
        fixture.finish(reply);
        check(reply.join() == InsertionResult.END_COLLAPSED && !fixture.devices.getLast().expanded,
            "single collapse confirmed");
    }

    private static void singleInsertionReplies() throws Exception {
        try (var server = new LocalCommandServer(0, request -> InsertionResult.END, (request, collapse) -> {
            check(collapse != request.label().equals("verified"), "only the collapse route must request folding");
            return CompletableFuture.completedFuture(switch (request.label()) {
                case "missing" -> InsertionResult.INSERTION_UNVERIFIED;
                case "expanded" -> InsertionResult.COLLAPSE_UNVERIFIED;
                case "collapsed" -> InsertionResult.END_COLLAPSED;
                case "verified" -> InsertionResult.END_INSERTED;
                default -> throw new AssertionError("Unexpected test insertion: " + request.label());
            });
        }, null, null, null, null, Runnable::run)) {
            String collapseRoute = "/insert-collapsed/clap";
            checkReply(post(server.port(), collapseRoute, "missing"), 409, "error insertion_unverified result_unknown");
            checkReply(post(server.port(), collapseRoute, "collapsed"), 202, "accepted collapsed position=End");
            checkReply(post(server.port(), "/insert/clap", "ordinary"), 202, "accepted result_unverified position=End");
            checkReply(post(server.port(), "/insert-verified/clap", "verified"), 202, "accepted inserted position=End");
            checkReply(post(server.port(), collapseRoute, "expanded"), 409, "error collapse_unverified inserted");
        }
    }

    private static void checkReply(HttpResponse<String> reply, int status, String message) {
        check(reply.statusCode() == status && reply.body().equals(message + "\n"),
            "expected " + status + " " + message + ", got " + reply.statusCode() + " " + reply.body());
    }

    private static void stopsAtFailure(InsertionResult expected, String flags, String error, int count)
        throws Exception {
        var fixture = new Fixture();
        fixture.failB = expected;
        try (var server = server(steps -> {
            var result = fixture.insertion.insertBatch(steps, false);
            try {
                fixture.finish(result);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new AssertionError(e);
            }
            return result;
        })) {
            var reply = post(server.port(), "clap\t\tA\nclap\t" + flags + "\tB\nclap\t\tC");
            check(reply.statusCode() == 409, "status for " + expected + ": " + reply.body());
            check(reply.body().equals("accepted inserted position=End\nerror " + error
                + " confirmed_insertions=" + count + "\n"), "result for " + expected + ": " + reply.body());
        }
        check(fixture.requests.equals(List.of("A", "B")), "C must not be requested after " + expected);
        List<String> expectedNames = expected == InsertionResult.INSERTION_UNVERIFIED
            ? List.of("B", "X", "Y", "A") : List.of("X", "Y", "A", "B");
        check(fixture.names().equals(expectedNames), "confirmed devices remain after " + expected);
    }

    private static void rejectsBatchBeforeDispatch() throws Exception {
        try (var server = server(steps -> { throw new AssertionError("Invalid batch was dispatched"); })) {
            var invalid = post(server.port(), "clap\t\tA\nbitwig-native\t\tINVALID");
            check(invalid.statusCode() == 400
                && invalid.body().equals("error invalid_device_id item=2 confirmed_insertions=0\n"),
                "invalid final ID: " + invalid.body());
            var missing = post(server.port(), "clap\t\tA\nbitwig-preset\t\t/missing-bitwig-preset.bwpreset");
            check(missing.statusCode() == 400
                && missing.body().equals("error preset_unavailable item=2 confirmed_insertions=0\n"),
                "missing final preset: " + missing.body());
        }
    }

    private static LocalCommandServer server(
        Function<List<Step>, CompletableFuture<List<InsertionResult>>> insert
    ) throws IOException {
        return new LocalCommandServer(0, null, null, insert, null, null, null, Runnable::run);
    }

    private static HttpResponse<String> post(int port, String body) throws Exception {
        return post(port, "/insert-batch", body);
    }

    private static HttpResponse<String> post(int port, String path, String body) throws Exception {
        var request = HttpRequest.newBuilder(URI.create("http://127.0.0.1:" + port + path))
            .header("X-Bitwig-Device-Launcher", "1")
            .header("X-Bitwig-Device-Launcher-Position", "End")
            .POST(HttpRequest.BodyPublishers.ofString(body)).build();
        try (var client = HttpClient.newHttpClient()) {
            return client.send(request, HttpResponse.BodyHandlers.ofString());
        }
    }

    private static Step step(String name, boolean collapse, boolean hideWindow) {
        return new Step(new DeviceInsertion(name, null, target -> target.insertCLAPDevice(name)),
            collapse, hideWindow);
    }

    private static final class Slot {
        final String name;
        boolean open = true;
        boolean expanded = true;

        Slot(String name) {
            this.name = name;
        }
    }

    private static final class Fixture {
        final ArrayList<Slot> devices = new ArrayList<>(List.of(new Slot("X"), new Slot("Y")));
        final List<String> requests = new ArrayList<>();
        final ArrayDeque<Runnable> tasks = new ArrayDeque<>();
        int selected;
        Slot pinnedDevice;
        boolean pinned;
        boolean subscribed;
        boolean siblingBankExistsAfterDetach;
        boolean staleCursorPosition;
        boolean windowClosedBeforeB;
        InsertionResult failB;
        final VerifiedInsertion insertion;

        Fixture() {
            var bank = bank(false);
            var siblings = bank(true);
            var anchor = proxy(PinnableCursorDevice.class, (p, method, args) -> switch (method.getName()) {
                case "isPinned" -> writable(() -> pinned, value -> pinned = value);
                case "selectDevice" -> { pinnedDevice = devices.get(selected); yield null; }
                case "exists" -> value(BooleanValue.class, () -> true);
                case "position" -> value(IntegerValue.class, () -> staleCursorPosition ? -1 : devices.indexOf(pinnedDevice));
                case "createEqualsValue" -> {
                    int index = ((Device) args[0]).position().get();
                    yield value(BooleanValue.class,
                        () -> subscribed && index < devices.size() && devices.get(index) == pinnedDevice);
                }
                case "createSiblingsDeviceBank" -> siblings;
                case "afterDeviceInsertionPoint" -> point(devices.indexOf(pinnedDevice) + 1);
                default -> throw new AssertionError(method);
            });
            var track = proxy(CursorTrack.class, (p, method, args) -> switch (method.getName()) {
                case "channelId" -> value(StringValue.class, () -> "track");
                case "exists" -> value(BooleanValue.class, () -> true);
                case "createCursorDevice" -> anchor;
                case "createDeviceBank" -> bank;
                case "endOfDeviceChainInsertionPoint" -> point(devices.size());
                default -> throw new AssertionError(method);
            });
            var selection = proxy(PinnableCursorDevice.class, (p, method, args) -> switch (method.getName()) {
                case "position" -> value(IntegerValue.class, () -> staleCursorPosition ? -1 : selected);
                default -> throw new AssertionError(method);
            });
            var host = proxy(ControllerHost.class, (p, method, args) -> {
                check(method.getName().equals("scheduleTask"), method.getName());
                tasks.add((Runnable) args[0]);
                return null;
            });
            insertion = new VerifiedInsertion(host, track, selection);
        }

        void finish(CompletableFuture<?> reply) throws InterruptedException {
            for (int poll = 0; !reply.isDone() && poll < 300; poll++) {
                Thread.sleep(25);
                tasks.removeFirst().run();
            }
            check(reply.isDone(), "insertion did not finish");
        }

        List<String> names() {
            return devices.stream().map(slot -> slot.name).toList();
        }

        private DeviceBank bank(boolean siblingBank) {
            return proxy(DeviceBank.class, (p, method, args) -> switch (method.getName()) {
                case "setSkipDisabledItems" -> null;
                case "getSizeOfBank" -> VerifiedInsertion.BANK_SIZE;
                case "itemCount" -> value(IntegerValue.class, () -> siblingBank && !subscribed ? 0 : devices.size());
                case "getItemAt" -> device((int) args[0], siblingBank);
                case "exists" -> value(BooleanValue.class, () -> !siblingBank || subscribed || siblingBankExistsAfterDetach);
                case "isSubscribed" -> subscribed;
                case "subscribe" -> { subscribed = true; yield null; }
                case "unsubscribe" -> { subscribed = false; yield null; }
                default -> throw new AssertionError(method);
            });
        }

        private Device device(int index, boolean siblingBank) {
            return proxy(Device.class, (p, method, args) -> switch (method.getName()) {
                case "exists" -> value(BooleanValue.class, () -> (!siblingBank || subscribed) && index < devices.size());
                case "position" -> value(IntegerValue.class, () -> index);
                case "name" -> value(StringValue.class, () -> devices.get(index).name);
                case "deviceType" -> value(EnumValue.class, () -> "CLAP");
                case "isPlugin" -> value(BooleanValue.class, () -> true);
                case "isExpanded" -> writable(() -> devices.get(index).expanded, expanded -> {
                    if (!blocked(index, InsertionResult.COLLAPSE_UNVERIFIED)) {
                        devices.get(index).expanded = expanded;
                    }
                });
                case "isWindowOpen" -> writable(() -> devices.get(index).open, open -> {
                    if (!blocked(index, InsertionResult.WINDOW_HIDE_UNVERIFIED)) {
                        devices.get(index).open = open;
                    }
                });
                case "afterDeviceInsertionPoint" -> point(index + 1);
                default -> throw new AssertionError(method);
            });
        }

        private boolean blocked(int index, InsertionResult failure) {
            return devices.get(index).name.equals("B") && failB == failure;
        }

        private InsertionPoint point(int index) {
            return proxy(InsertionPoint.class, (p, method, args) -> {
                check(method.getName().equals("insertCLAPDevice"), method.getName());
                String name = (String) args[0];
                requests.add(name);
                if (name.equals("B")) {
                    windowClosedBeforeB = devices.stream().anyMatch(slot -> slot.name.equals("A") && !slot.open);
                }
                int actualIndex = name.equals("B") && failB == InsertionResult.INSERTION_UNVERIFIED ? 0 : index;
                devices.add(actualIndex, new Slot(name));
                selected = devices.size() - 1;
                return null;
            });
        }
    }

    private static <T> T value(Class<T> type, Supplier<?> getter) {
        return proxy(type, (p, method, args) -> switch (method.getName()) {
            case "markInterested" -> null;
            case "get" -> getter.get();
            default -> throw new AssertionError(method);
        });
    }

    private static SettableBooleanValue writable(Supplier<Boolean> getter, Consumer<Boolean> setter) {
        return proxy(SettableBooleanValue.class, (p, method, args) -> switch (method.getName()) {
            case "markInterested" -> null;
            case "get" -> getter.get();
            case "set" -> { setter.accept((boolean) args[0]); yield null; }
            default -> throw new AssertionError(method);
        });
    }

    private static <T> T proxy(Class<T> type, InvocationHandler handler) {
        return type.cast(Proxy.newProxyInstance(type.getClassLoader(), new Class<?>[] {type}, handler));
    }

    private static void check(boolean condition, String description) {
        if (!condition) {
            throw new AssertionError(description);
        }
    }
}
