package dev.devicelauncher;

import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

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

final class ChainControl {
    private static final UUID CHAIN_ID = UUID.fromString("c86d21fb-d544-4daf-a1bf-57de22aa320c");
    private static final int MAX_DEVICES = 128;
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

    private enum Stage { PINNING, INSERTING, SELECTING_CONTAINER, FINDING_SLOT, MOVING, REMOVING_EMPTY_CHAIN }

    private record DeviceState(String name, String type, boolean plugin) {}

    private final ControllerHost host;
    private final CursorTrack track;
    private final PinnableCursorDevice selection;
    private final PinnableCursorDevice anchor;
    private final PinnableCursorDevice container;
    private final DeviceBank source;
    private final DeviceBank outer;
    private final DeviceBank inner;
    private final DeviceBank nativeChains;
    private final DeviceSlot slot;
    private final BooleanValue nativeContainer;
    private final BooleanValue selectionAtAnchor;
    private final BooleanValue sameSourceChain;
    private final List<BooleanValue> selectionAtSourcePosition;
    private final List<BooleanValue> anchorAtSourcePosition;
    private final List<BooleanValue> containerAtSourcePosition;
    private final List<BooleanValue> containerAtOuterPosition;
    private final List<BooleanValue> containerIsNativeChain;

    private Stage stage;
    private CompletableFuture<Reply> inFlight;
    private long deadline;
    private long waitingDeadline;
    private List<DeviceState> original;
    private List<DeviceState> inserted;
    private List<DeviceState> moved;
    private List<DeviceState> remaining;
    private int first;
    private int last;
    private DeviceState containerState;
    private String destinationFailure;

    ChainControl(ControllerHost host, CursorTrack track, PinnableCursorDevice selection) {
        this.host = host;
        this.track = track;
        this.selection = selection;
        anchor = track.createCursorDevice("chain-start", "Chain Start", 0, CursorDeviceFollowMode.FOLLOW_SELECTION);
        container = track.createCursorDevice("chain-container", "Chain Container", 0, CursorDeviceFollowMode.FOLLOW_SELECTION);
        anchor.isPinned().set(false);
        container.isPinned().set(false);
        for (var cursor : List.of(anchor, container)) {
            cursor.exists().markInterested();
            cursor.isPinned().markInterested();
        }
        selectionAtAnchor = selection.createEqualsValue(anchor);
        selectionAtAnchor.markInterested();
        sameSourceChain = selection.deviceChain().createEqualsValue(anchor.deviceChain());
        sameSourceChain.markInterested();

        source = anchor.createSiblingsDeviceBank(MAX_DEVICES + 1);
        outer = container.createSiblingsDeviceBank(MAX_DEVICES + 1);
        slot = container.getCursorSlot();
        slot.exists().markInterested();
        container.slotNames().markInterested();
        inner = slot.createDeviceBank(MAX_DEVICES);
        // Bitwig 6.1 exposes the UUID-specific proxy's existence through SpecificDevice.
        if (container.createSpecificBitwigDevice(CHAIN_ID) instanceof SpecificDevice specific) {
            nativeContainer = specific.exists();
            nativeContainer.markInterested();
            nativeChains = null;
            containerIsNativeChain = List.of();
        } else {
            nativeContainer = null;
            nativeChains = anchor.createSiblingsDeviceBank(MAX_DEVICES + 1);
            nativeChains.setDeviceMatcher(host.createBitwigDeviceMatcher(CHAIN_ID));
            nativeChains.itemCount().markInterested();
            containerIsNativeChain = observeIdentity(container, nativeChains);
        }
        observe(source);
        observe(outer);
        observe(inner);
        selectionAtSourcePosition = observeIdentity(selection, source);
        anchorAtSourcePosition = observeIdentity(anchor, source);
        containerAtSourcePosition = observeIdentity(container, source);
        containerAtOuterPosition = observeIdentity(container, outer);
    }

    CompletableFuture<Reply> request(Command command) {
        if (inFlight != null) {
            return CompletableFuture.completedFuture(Reply.conflict("chain_command_in_progress"));
        }
        if (command == Command.CANCEL) {
            reset();
            return CompletableFuture.completedFuture(Reply.state("chain_cancelled"));
        }
        expireWaiting();
        if (original != null && (!anchor.exists().get() || !anchor.isPinned().get()
            || !anchorAtSourcePosition.get(first).get() || !original.equals(snapshot(source)))) {
            reset();
            if (command == Command.ADVANCE) {
                return CompletableFuture.completedFuture(Reply.conflict("chain_start_changed"));
            }
        }
        if (command == Command.STATUS) {
            return CompletableFuture.completedFuture(original == null ? Reply.state("chain_idle") : waiting());
        }
        if (!track.exists().get() || !selection.exists().get()) {
            return CompletableFuture.completedFuture(Reply.conflict("no_selected_device"));
        }
        if (track.isPinned().get() || selection.isPinned().get()) {
            return CompletableFuture.completedFuture(Reply.conflict("cursor_pinned"));
        }

        int position = matchingPosition(selectionAtSourcePosition, source.itemCount().get());
        if (original == null) {
            if (!selectionAtAnchor.get()) {
                return CompletableFuture.completedFuture(Reply.conflict("chain_selection_unavailable"));
            }
            List<DeviceState> devices = snapshot(source);
            if (devices == null || position < 0 || position >= devices.size() || devices.size() > MAX_DEVICES) {
                return CompletableFuture.completedFuture(Reply.conflict("chain_range_unavailable"));
            }
            first = position;
            original = devices;
            return startStage(Stage.PINNING, () -> anchor.isPinned().set(true));
        }

        if (!sameSourceChain.get()) {
            return CompletableFuture.completedFuture(Reply.conflict("chain_end_in_different_chain"));
        }
        if (position < first || position >= original.size()) {
            return CompletableFuture.completedFuture(Reply.conflict("chain_end_outside_range"));
        }
        last = position;
        return startStage(Stage.INSERTING, () -> anchor.beforeDeviceInsertionPoint().insertBitwigDevice(CHAIN_ID));
    }

    void tick() {
        if (inFlight == null) {
            expireWaiting();
            return;
        }
        try {
            boolean timedOut = System.nanoTime() >= deadline;
            switch (stage) {
                case PINNING -> checkAnchor(timedOut);
                case INSERTING -> findContainer(timedOut);
                case SELECTING_CONTAINER -> selectSlot(timedOut);
                case FINDING_SLOT -> moveRange(timedOut);
                case MOVING -> checkMove(timedOut);
                case REMOVING_EMPTY_CHAIN -> checkRemoval(timedOut);
            }
        } catch (RuntimeException e) {
            reportException(e);
        }
    }

    private void checkAnchor(boolean timedOut) {
        if (anchor.isPinned().get() && anchor.exists().get() && anchorAtSourcePosition.get(first).get()
            && selectionAtAnchor.get() && original.equals(snapshot(source))) {
            CompletableFuture<Reply> reply = inFlight;
            inFlight = null;
            stage = null;
            waitingDeadline = System.nanoTime() + WAIT_TIMEOUT_NANOS;
            reply.complete(waiting());
        } else if (timedOut) {
            finish(Reply.conflict("chain_start_unavailable"));
        }
    }

    private void findContainer(boolean timedOut) {
        List<DeviceState> devices = snapshot(source);
        if (!timedOut && anchor.exists().get() && anchorAtSourcePosition.get(first + 1).get()
            && devices != null && devices.size() == original.size() + 1
            && devices.subList(0, first).equals(original.subList(0, first))
            && devices.subList(first + 1, devices.size()).equals(original.subList(first, original.size()))) {
            inserted = devices;
            containerState = devices.get(first);
            // Select the new device before pinning. The cursor must show the actual insertion target.
            source.getItemAt(first).selectInEditor();
            enter(Stage.SELECTING_CONTAINER);
        } else if (timedOut) {
            finish(Reply.conflict("chain_insertion_unverified"));
        }
    }

    private void selectSlot(boolean timedOut) {
        String[] names = container.slotNames().get();
        if (!timedOut && matchesInsertedContainer() && names.length == 1) {
            container.isPinned().set(true);
            if (slot instanceof CursorDeviceSlot selectable) {
                selectable.selectSlot(names[0]);
            }
            enter(Stage.FINDING_SLOT);
        } else if (timedOut) {
            String reason = !containerAtSourcePosition.get(first).get() ? "chain_not_selected"
                : !isNativeChain() ? "chain_id_mismatch" : "slot_count_" + names.length;
            removeEmptyContainer("chain_destination_unverified reason=" + reason);
        }
    }

    private void moveRange(boolean timedOut) {
        if (!timedOut && anchor.exists().get() && anchor.isPinned().get() && anchorAtSourcePosition.get(first + 1).get()
            && container.isPinned().get() && matchesInsertedContainer()
            && slot.exists().get() && inner.itemCount().get() == 0) {
            moved = List.copyOf(original.subList(first, last + 1));
            remaining = new ArrayList<>(original.subList(0, first));
            remaining.add(containerState);
            remaining.addAll(original.subList(last + 1, original.size()));
            Device[] devices = new Device[moved.size()];
            for (int index = 0; index < devices.length; index++) {
                devices[index] = source.getItemAt(first + 1 + index);
            }
            enter(Stage.MOVING);
            slot.startOfDeviceChainInsertionPoint().moveDevices(devices);
        } else if (timedOut) {
            String reason = !container.isPinned().get() ? "chain_not_pinned"
                : !slot.exists().get() ? "slot_unavailable"
                : inner.itemCount().get() != 0 ? "slot_not_empty" : "source_changed";
            removeEmptyContainer("chain_destination_unverified reason=" + reason);
        }
    }

    private void checkMove(boolean timedOut) {
        if (container.exists().get() && container.isPinned().get() && containerAtOuterPosition.get(first).get()
            && slot.exists().get() && moved.equals(snapshot(inner)) && remaining.equals(snapshot(outer))) {
            finish(Reply.state("chain_completed count=" + moved.size()));
        } else if (timedOut) {
            removeEmptyContainer("chain_move_unverified");
        }
    }

    private void removeEmptyContainer(String failure) {
        if (matchesInsertedContainer()
            && slot.exists().get() && inner.itemCount().get() == 0) {
            destinationFailure = failure;
            enter(Stage.REMOVING_EMPTY_CHAIN);
            source.getItemAt(first).deleteObject();
            return;
        }
        finish(Reply.conflict(failure + " result_unknown"));
    }

    private void checkRemoval(boolean timedOut) {
        if (original.equals(snapshot(source))) {
            finish(Reply.conflict(destinationFailure + " empty_chain_removed"));
        } else if (timedOut) {
            finish(Reply.conflict("chain_cleanup_unverified result_unknown"));
        }
    }

    private boolean matchesInsertedContainer() {
        return container.exists().get() && containerAtSourcePosition.get(first).get()
            && isNativeChain() && inserted.equals(snapshot(source));
    }

    private boolean isNativeChain() {
        return nativeContainer != null ? nativeContainer.get()
            : matchingPosition(containerIsNativeChain, nativeChains.itemCount().get()) >= 0;
    }

    private Reply waiting() {
        String name = original.get(first).name().replaceAll("[\\p{Cntrl}\\p{Zl}\\p{Zp}]", " ").strip();
        long remainingMillis = Math.max(1, TimeUnit.NANOSECONDS.toMillis(waitingDeadline - System.nanoTime()));
        return new Reply(202, "accepted chain_waiting " + (name.isEmpty() ? "Device " + (first + 1) : name),
            remainingMillis);
    }

    private void expireWaiting() {
        if (waitingDeadline != 0 && System.nanoTime() - waitingDeadline >= 0) {
            reset();
        }
    }

    private void enter(Stage next) {
        stage = next;
        deadline = System.nanoTime() + STAGE_TIMEOUT_NANOS;
    }

    private CompletableFuture<Reply> startStage(Stage next, Runnable action) {
        var reply = new CompletableFuture<Reply>();
        inFlight = reply;
        enter(next);
        try {
            action.run();
        } catch (RuntimeException e) {
            reportException(e);
        }
        return reply;
    }

    private void reportException(RuntimeException failure) {
        host.errorln("Chain command failed: " + failure);
        finish(new Reply(500, "error chain_operation_failed result_unknown"));
    }

    private void finish(Reply result) {
        CompletableFuture<Reply> reply = inFlight;
        reset();
        reply.complete(result);
    }

    private void reset() {
        original = null;
        inserted = null;
        moved = null;
        remaining = null;
        containerState = null;
        destinationFailure = null;
        waitingDeadline = 0;
        stage = null;
        inFlight = null;
        anchor.isPinned().set(false);
        container.isPinned().set(false);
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

    private static List<BooleanValue> observeIdentity(Device cursor, DeviceBank bank) {
        var values = new ArrayList<BooleanValue>(bank.getSizeOfBank());
        for (int index = 0; index < bank.getSizeOfBank(); index++) {
            Device device = bank.getItemAt(index);
            device.exists().markInterested();
            BooleanValue equal = cursor.createEqualsValue(device);
            equal.markInterested();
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
