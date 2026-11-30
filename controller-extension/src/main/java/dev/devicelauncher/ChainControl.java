package dev.devicelauncher;

import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

import com.bitwig.extension.controller.api.BooleanValue;
import com.bitwig.extension.controller.api.ControllerHost;
import com.bitwig.extension.controller.api.CursorDeviceFollowMode;
import com.bitwig.extension.controller.api.CursorDeviceSlot;
import com.bitwig.extension.controller.api.CursorTrack;
import com.bitwig.extension.controller.api.Device;
import com.bitwig.extension.controller.api.DeviceBank;
import com.bitwig.extension.controller.api.DeviceSlot;
import com.bitwig.extension.controller.api.PinnableCursorDevice;
import com.bitwig.extension.controller.api.SpecificDevice;
import com.bitwig.extension.controller.api.Subscribable;
import com.bitwig.extension.controller.api.Value;

final class ChainControl {
    private static final UUID CHAIN_ID = UUID.fromString("c86d21fb-d544-4daf-a1bf-57de22aa320c");
    private static final int MAX_DEVICES = 128;
    private static final long PROGRESS_INTERVAL_MS = 100;
    private static final long WAIT_TIMEOUT_NANOS = TimeUnit.SECONDS.toNanos(10);
    private static final long STAGE_TIMEOUT_NANOS = TimeUnit.MILLISECONDS.toNanos(650);

    enum Command { ADVANCE, CANCEL, STATUS }

    record Reply(int status, String message, long waitingMillis) {
        Reply(int status, String message) {
            this(status, message, 0);
        }

        static Reply conflict(String reason) {
            return new Reply(409, "error " + reason);
        }

        static Reply state(String state) {
            return new Reply(202, "accepted " + state);
        }
    }

    private sealed interface State permits Idle, Running, Waiting {}

    private enum Idle implements State { INSTANCE }

    private sealed interface Running extends State permits Pinning, Grouping {
        CompletableFuture<Reply> reply();
        long deadline();
    }

    private record Start(int first, List<DeviceState> original) {}

    private record Pinning(CompletableFuture<Reply> reply, long deadline) implements Running {}

    private record Waiting(Start start, long deadline) implements State {}

    private enum Stage { INSERTING, SELECTING_CONTAINER, FINDING_SLOT, MOVING, REMOVING_EMPTY_CHAIN }

    private record ExpectedMove(List<DeviceState> inner, List<DeviceState> outer) {}

    private static final class Grouping implements Running {
        private final Start start;
        private final int last;
        private final CompletableFuture<Reply> reply = new CompletableFuture<>();
        private Stage stage;
        private long deadline;
        private List<DeviceState> inserted;
        private ExpectedMove expectedMove;
        private String destinationFailure;

        Grouping(Start start, int last) {
            this.start = start;
            this.last = last;
            enter(Stage.INSERTING);
        }

        void enter(Stage next) {
            stage = next;
            deadline = System.nanoTime() + STAGE_TIMEOUT_NANOS;
        }

        @Override
        public CompletableFuture<Reply> reply() {
            return reply;
        }

        @Override
        public long deadline() {
            return deadline;
        }
    }

    private record DeviceState(String name, String type, boolean plugin) {}

    private final ControllerHost host;
    private final CursorTrack track;
    private final PinnableCursorDevice selection;
    private final PinnableCursorDevice anchor;
    private final PinnableCursorDevice container;
    private final DeviceBank source;
    private final BooleanValue sourceFirstDeviceExists;
    private final DeviceBank outer;
    private final DeviceBank inner;
    private final DeviceBank nativeChains;
    private final DeviceSlot slot;
    private final BooleanValue nativeContainer;
    private final BooleanValue sameSourceChain;
    private final List<BooleanValue> selectionAtSourcePosition;
    private final List<BooleanValue> anchorAtSourcePosition;
    private final List<BooleanValue> containerAtSourcePosition;
    private final List<BooleanValue> containerAtOuterPosition;
    private final List<BooleanValue> containerIsNativeChain;
    private final List<Subscribable> groupingSubscriptions = new ArrayList<>();

    private State state = Idle.INSTANCE;
    private boolean sourceSubscribed;
    private int subscribedGroupingCount;

    ChainControl(ControllerHost host, CursorTrack track, PinnableCursorDevice selection) {
        this.host = host;
        this.track = track;
        this.selection = selection;
        anchor = track.createCursorDevice("chain-start", "Chain Start", 0, CursorDeviceFollowMode.FOLLOW_SELECTION);
        container = track.createCursorDevice("chain-container", "Chain Container", 0, CursorDeviceFollowMode.FOLLOW_SELECTION);
        anchor.isPinned().set(false);
        container.isPinned().set(false);
        anchor.exists().markInterested();
        anchor.isPinned().markInterested();
        observeWhileGrouping(container.exists());
        observeWhileGrouping(container.isPinned());
        sameSourceChain = selection.deviceChain().createEqualsValue(anchor.deviceChain());
        sameSourceChain.markInterested();

        source = anchor.createSiblingsDeviceBank(MAX_DEVICES + 1);
        outer = container.createSiblingsDeviceBank(MAX_DEVICES + 1);
        slot = container.getCursorSlot();
        observeWhileGrouping(slot.exists());
        observeWhileGrouping(container.slotNames());
        inner = slot.createDeviceBank(MAX_DEVICES);
        // Bitwig 6.1 exposes the UUID-specific proxy's existence through SpecificDevice.
        if (container.createSpecificBitwigDevice(CHAIN_ID) instanceof SpecificDevice specific) {
            nativeContainer = specific.exists();
            observeWhileGrouping(nativeContainer);
            nativeChains = null;
            containerIsNativeChain = List.of();
        } else {
            nativeContainer = null;
            nativeChains = anchor.createSiblingsDeviceBank(MAX_DEVICES + 1);
            nativeChains.setDeviceMatcher(host.createBitwigDeviceMatcher(CHAIN_ID));
            nativeChains.itemCount().markInterested();
            pauseWhileIdle(nativeChains);
            containerIsNativeChain = observeIdentity(container, nativeChains, this::observeWhileGrouping);
        }
        observe(source);
        sourceFirstDeviceExists = source.getItemAt(0).exists();
        if (source.isSubscribed()) {
            source.unsubscribe();
        }
        observe(outer);
        observe(inner);
        // Pausing each bank detaches its device list and all of its item targets.
        pauseWhileIdle(outer);
        pauseWhileIdle(inner);
        selectionAtSourcePosition = observeIdentity(selection, source, Value::markInterested);
        anchorAtSourcePosition = observeIdentity(anchor, source, Value::markInterested);
        containerAtSourcePosition = observeIdentity(container, source, this::observeWhileGrouping);
        containerAtOuterPosition = observeIdentity(container, outer, this::observeWhileGrouping);
    }

    CompletableFuture<Reply> request(Command command) {
        if (state instanceof Running) {
            return CompletableFuture.completedFuture(Reply.conflict("chain_command_in_progress"));
        }
        if (command == Command.CANCEL) {
            reset();
            return CompletableFuture.completedFuture(Reply.state("chain_cancelled"));
        }
        expireWaiting();
        if (state instanceof Waiting waiting && !startStillValid(waiting.start())) {
            reset();
            if (command == Command.ADVANCE) {
                return CompletableFuture.completedFuture(Reply.conflict("chain_start_changed"));
            }
        }
        if (command == Command.STATUS) {
            return CompletableFuture.completedFuture(
                state instanceof Waiting waiting ? waitingReply(waiting) : Reply.state("chain_idle"));
        }
        if (!track.exists().get() || !selection.exists().get()) {
            return CompletableFuture.completedFuture(Reply.conflict("no_selected_device"));
        }
        if (track.isPinned().get() || selection.isPinned().get()) {
            return CompletableFuture.completedFuture(Reply.conflict("cursor_pinned"));
        }

        if (state instanceof Waiting waiting) {
            int position = matchingPosition(selectionAtSourcePosition, source.itemCount().get());
            return beginGrouping(waiting.start(), position);
        }
        return beginPinning();
    }

    private CompletableFuture<Reply> beginPinning() {
        var pinning = new Pinning(new CompletableFuture<>(), System.nanoTime() + STAGE_TIMEOUT_NANOS);
        return begin(pinning, () -> {
            anchor.selectDevice(selection);
            anchor.isPinned().set(true);
        });
    }

    private CompletableFuture<Reply> beginGrouping(Start start, int position) {
        if (!sameSourceChain.get()) {
            return CompletableFuture.completedFuture(Reply.conflict("chain_end_in_different_chain"));
        }
        if (position < start.first() || position >= start.original().size()) {
            return CompletableFuture.completedFuture(Reply.conflict("chain_end_outside_range"));
        }
        return begin(new Grouping(start, position), () -> {
            // Start receiving updates before insertion so the existing readback checks can use them.
            for (Subscribable subscription : groupingSubscriptions) {
                subscription.subscribe();
                subscribedGroupingCount++;
            }
            anchor.beforeDeviceInsertionPoint().insertBitwigDevice(CHAIN_ID);
        });
    }

    private void scheduleProgress(Running operation) {
        host.scheduleTask(() -> {
            if (state == operation) {
                checkProgress(operation);
            }
        }, PROGRESS_INTERVAL_MS);
    }

    private void checkProgress(Running operation) {
        try {
            boolean timedOut = System.nanoTime() >= operation.deadline();
            switch (operation) {
                case Pinning pinning -> checkAnchor(pinning, timedOut);
                case Grouping grouping -> {
                    switch (grouping.stage) {
                        case INSERTING -> findContainer(grouping, timedOut);
                        case SELECTING_CONTAINER -> selectSlot(grouping, timedOut);
                        case FINDING_SLOT -> moveRange(grouping, timedOut);
                        case MOVING -> checkMove(grouping, timedOut);
                        case REMOVING_EMPTY_CHAIN -> checkRemoval(grouping, timedOut);
                    }
                }
            }
            if (state == operation) {
                scheduleProgress(operation);
            }
        } catch (RuntimeException e) {
            reportException(operation, e);
        }
    }

    private boolean startStillValid(Start start) {
        return anchor.exists().get() && anchor.isPinned().get()
            && anchorAtSourcePosition.get(start.first()).get() && start.original().equals(snapshot(source));
    }

    private void checkAnchor(Pinning pinning, boolean timedOut) {
        if (timedOut) {
            finish(pinning, Reply.conflict("chain_start_unavailable"));
            return;
        }
        if (!anchor.isPinned().get() || !anchor.exists().get()) {
            return;
        }
        if (!sourceSubscribed) {
            subscribeToSourceWhenDetached();
            return;
        }
        if (sourceFirstDeviceExists.get()) {
            captureStart(pinning);
        }
    }

    private void subscribeToSourceWhenDetached() {
        // Let the previous bank attachment clear before requesting a fresh list.
        if (!sourceFirstDeviceExists.get()) {
            source.subscribe();
            sourceSubscribed = true;
        }
    }

    private void captureStart(Pinning pinning) {
        int count = source.itemCount().get();
        if (count > MAX_DEVICES) {
            finish(pinning, Reply.conflict("chain_range_unavailable"));
            return;
        }
        int first = matchingPosition(anchorAtSourcePosition, count);
        List<DeviceState> devices = first < 0 ? null : snapshot(source);
        if (devices != null && first < devices.size()) {
            var waiting = new Waiting(new Start(first, devices), System.nanoTime() + WAIT_TIMEOUT_NANOS);
            state = waiting;
            scheduleExpiry(waiting);
            pinning.reply().complete(waitingReply(waiting));
        }
    }

    private void findContainer(Grouping grouping, boolean timedOut) {
        int first = grouping.start.first();
        List<DeviceState> original = grouping.start.original();
        List<DeviceState> devices = snapshot(source);
        if (!timedOut && anchor.exists().get() && anchorAtSourcePosition.get(first + 1).get()
            && devices != null && devices.size() == original.size() + 1
            && devices.subList(0, first).equals(original.subList(0, first))
            && devices.subList(first + 1, devices.size()).equals(original.subList(first, original.size()))) {
            grouping.inserted = devices;
            // Select the new device before pinning. The cursor must show the actual insertion target.
            source.getItemAt(first).selectInEditor();
            grouping.enter(Stage.SELECTING_CONTAINER);
        } else if (timedOut) {
            finish(grouping, Reply.conflict("chain_insertion_unverified"));
        }
    }

    private void selectSlot(Grouping grouping, boolean timedOut) {
        String[] names = container.slotNames().get();
        if (!timedOut && matchesInsertedContainer(grouping) && names.length == 1) {
            container.isPinned().set(true);
            if (slot instanceof CursorDeviceSlot selectable) {
                selectable.selectSlot(names[0]);
            }
            grouping.enter(Stage.FINDING_SLOT);
        } else if (timedOut) {
            String reason = !containerAtSourcePosition.get(grouping.start.first()).get() ? "chain_not_selected"
                : !isNativeChain() ? "chain_id_mismatch" : "slot_count_" + names.length;
            removeEmptyContainer(grouping, "chain_destination_unverified reason=" + reason);
        }
    }

    private void moveRange(Grouping grouping, boolean timedOut) {
        int first = grouping.start.first();
        if (!timedOut && anchor.exists().get() && anchor.isPinned().get() && anchorAtSourcePosition.get(first + 1).get()
            && container.isPinned().get() && matchesInsertedContainer(grouping)
            && slot.exists().get() && inner.itemCount().get() == 0) {
            List<DeviceState> original = grouping.start.original();
            List<DeviceState> moved = List.copyOf(original.subList(first, grouping.last + 1));
            var remaining = new ArrayList<>(original.subList(0, first));
            remaining.add(grouping.inserted.get(first));
            remaining.addAll(original.subList(grouping.last + 1, original.size()));
            grouping.expectedMove = new ExpectedMove(moved, remaining);
            Device[] devices = new Device[moved.size()];
            for (int index = 0; index < devices.length; index++) {
                devices[index] = source.getItemAt(first + 1 + index);
            }
            grouping.enter(Stage.MOVING);
            slot.startOfDeviceChainInsertionPoint().moveDevices(devices);
        } else if (timedOut) {
            String reason = !container.isPinned().get() ? "chain_not_pinned"
                : !slot.exists().get() ? "slot_unavailable"
                : inner.itemCount().get() != 0 ? "slot_not_empty" : "source_changed";
            removeEmptyContainer(grouping, "chain_destination_unverified reason=" + reason);
        }
    }

    private void checkMove(Grouping grouping, boolean timedOut) {
        int first = grouping.start.first();
        ExpectedMove expected = grouping.expectedMove;
        if (container.exists().get() && container.isPinned().get() && containerAtOuterPosition.get(first).get()
            && slot.exists().get() && expected.inner().equals(snapshot(inner)) && expected.outer().equals(snapshot(outer))) {
            finish(grouping, Reply.state("chain_completed count=" + expected.inner().size()));
        } else if (timedOut) {
            removeEmptyContainer(grouping, "chain_move_unverified");
        }
    }

    private void removeEmptyContainer(Grouping grouping, String failure) {
        if (matchesInsertedContainer(grouping)
            && slot.exists().get() && inner.itemCount().get() == 0) {
            grouping.destinationFailure = failure;
            grouping.enter(Stage.REMOVING_EMPTY_CHAIN);
            source.getItemAt(grouping.start.first()).deleteObject();
            return;
        }
        finish(grouping, Reply.conflict(failure + " result_unknown"));
    }

    private void checkRemoval(Grouping grouping, boolean timedOut) {
        if (grouping.start.original().equals(snapshot(source))) {
            finish(grouping, Reply.conflict(grouping.destinationFailure + " empty_chain_removed"));
        } else if (timedOut) {
            finish(grouping, Reply.conflict("chain_cleanup_unverified result_unknown"));
        }
    }

    private boolean matchesInsertedContainer(Grouping grouping) {
        return container.exists().get() && containerAtSourcePosition.get(grouping.start.first()).get()
            && isNativeChain() && grouping.inserted.equals(snapshot(source));
    }

    private boolean isNativeChain() {
        return nativeContainer != null ? nativeContainer.get()
            : matchingPosition(containerIsNativeChain, nativeChains.itemCount().get()) >= 0;
    }

    private Reply waitingReply(Waiting waiting) {
        int first = waiting.start().first();
        String name = waiting.start().original().get(first).name().replaceAll("[\\p{Cntrl}\\p{Zl}\\p{Zp}]", " ").strip();
        long remainingMillis = Math.max(1, TimeUnit.NANOSECONDS.toMillis(waiting.deadline() - System.nanoTime()));
        return new Reply(202, "accepted chain_waiting " + (name.isEmpty() ? "Device " + (first + 1) : name),
            remainingMillis);
    }

    private void expireWaiting() {
        if (state instanceof Waiting waiting && System.nanoTime() - waiting.deadline() >= 0) {
            reset();
        }
    }

    private void scheduleExpiry(Waiting waiting) {
        long remainingNanos = waiting.deadline() - System.nanoTime();
        long delay = Math.max(1, TimeUnit.NANOSECONDS.toMillis(remainingNanos - 1) + 1);
        host.scheduleTask(() -> {
            if (state == waiting) {
                expireWaiting();
                if (state == waiting) {
                    scheduleExpiry(waiting);
                }
            }
        }, delay);
    }

    private CompletableFuture<Reply> begin(Running operation, Runnable action) {
        state = operation;
        try {
            action.run();
            scheduleProgress(operation);
        } catch (RuntimeException e) {
            reportException(operation, e);
        }
        return operation.reply();
    }

    private void reportException(Running operation, RuntimeException failure) {
        host.errorln("Chain command failed: " + failure);
        finish(operation, new Reply(500, "error chain_operation_failed result_unknown"));
    }

    private void finish(Running operation, Reply result) {
        reset();
        operation.reply().complete(result);
    }

    private void reset() {
        state = Idle.INSTANCE;
        try {
            if (sourceSubscribed) {
                source.unsubscribe();
                sourceSubscribed = false;
            }
        } finally {
            try {
                anchor.isPinned().set(false);
                container.isPinned().set(false);
            } finally {
                while (subscribedGroupingCount > 0) {
                    groupingSubscriptions.get(--subscribedGroupingCount).unsubscribe();
                }
            }
        }
    }

    void stop() {
        if (state instanceof Running operation) {
            finish(operation, new Reply(503, "error controller_stopped result_unknown"));
        } else if (state instanceof Waiting) {
            reset();
        }
    }

    private void observeWhileGrouping(Value<?> value) {
        value.markInterested();
        pauseWhileIdle(value);
    }

    private void pauseWhileIdle(Subscribable subscription) {
        if (subscription.isSubscribed()) {
            subscription.unsubscribe();
        }
        groupingSubscriptions.add(subscription);
    }

    private static void observe(DeviceBank bank) {
        bank.setSkipDisabledItems(false);
        bank.itemCount().markInterested();
        for (int index = 0; index < bank.getSizeOfBank(); index++) {
            Device device = bank.getItemAt(index);
            device.exists().markInterested();
            device.position().markInterested();
            device.name().markInterested();
            device.deviceType().markInterested();
            device.isPlugin().markInterested();
        }
    }

    private static List<BooleanValue> observeIdentity(Device cursor, DeviceBank bank, Consumer<Value<?>> observeValue) {
        var values = new ArrayList<BooleanValue>(bank.getSizeOfBank());
        for (int index = 0; index < bank.getSizeOfBank(); index++) {
            BooleanValue equal = cursor.createEqualsValue(bank.getItemAt(index));
            observeValue.accept(equal);
            values.add(equal);
        }
        return values;
    }

    private static int matchingPosition(List<BooleanValue> values, int count) {
        for (int index = 0; index < Math.min(count, values.size()); index++) {
            if (values.get(index).get()) {
                return index;
            }
        }
        return -1;
    }

    private static List<DeviceState> snapshot(DeviceBank bank) {
        int count = bank.itemCount().get();
        if (count < 0 || count > bank.getSizeOfBank()) {
            return null;
        }
        var devices = new ArrayList<DeviceState>(count);
        for (int index = 0; index < count; index++) {
            Device device = bank.getItemAt(index);
            if (!device.exists().get() || device.position().get() != index) {
                return null;
            }
            devices.add(new DeviceState(device.name().get(), device.deviceType().get(), device.isPlugin().get()));
        }
        return devices;
    }
}
