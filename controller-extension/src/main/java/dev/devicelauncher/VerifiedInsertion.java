package dev.devicelauncher;

import static dev.devicelauncher.DeviceBankSnapshot.observe;
import static dev.devicelauncher.DeviceBankSnapshot.snapshot;

import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

import com.bitwig.extension.controller.api.BooleanValue;
import com.bitwig.extension.controller.api.ControllerHost;
import com.bitwig.extension.controller.api.CursorDeviceFollowMode;
import com.bitwig.extension.controller.api.CursorTrack;
import com.bitwig.extension.controller.api.DeviceBank;
import com.bitwig.extension.controller.api.PinnableCursorDevice;

import dev.devicelauncher.DeviceBankSnapshot.DeviceState;
import dev.devicelauncher.InsertionTestExtension.InsertionResult;

final class VerifiedInsertion {
    private static final int BANK_SIZE = 129;
    private static final int POLL_INTERVAL_MS = 25;
    private static final long TIMEOUT_NANOS = TimeUnit.MILLISECONDS.toNanos(3_000);

    private static final class Operation {
        final DeviceInsertion request;
        final String trackId;
        final boolean right;
        final boolean collapse;
        final DeviceBank bank;
        final long deadline = System.nanoTime() + TIMEOUT_NANOS;
        final CompletableFuture<InsertionResult> reply = new CompletableFuture<>();
        boolean pinRequested;
        boolean subscribed;
        int index;
        List<DeviceState> before;
        List<DeviceState> after;

        Operation(DeviceInsertion request, String trackId, boolean right, boolean collapse, DeviceBank bank) {
            this.request = request;
            this.trackId = trackId;
            this.right = right;
            this.collapse = collapse;
            this.bank = bank;
        }

        InsertionResult unverified() {
            if (before == null) {
                return InsertionResult.TARGET_UNAVAILABLE;
            }
            return after == null ? InsertionResult.INSERTION_UNVERIFIED : InsertionResult.COLLAPSE_UNVERIFIED;
        }
    }

    private final ControllerHost host;
    private final CursorTrack track;
    private final PinnableCursorDevice selection;
    private final PinnableCursorDevice anchor;
    private final BooleanValue anchorIsSelection;
    private final DeviceBank trackDevices;
    private final DeviceBank siblings;
    private Operation pending;

    VerifiedInsertion(ControllerHost host, CursorTrack track, PinnableCursorDevice selection) {
        this.host = host;
        this.track = track;
        this.selection = selection;
        track.channelId().markInterested();
        anchor = track.createCursorDevice("collapse-anchor", "Collapsed Insertion", 0,
            CursorDeviceFollowMode.FOLLOW_SELECTION);
        anchor.isPinned().markInterested();
        anchor.isPinned().set(false);
        anchor.exists().markInterested();
        anchor.position().markInterested();
        anchorIsSelection = anchor.createEqualsValue(selection);
        anchorIsSelection.markInterested();
        // Keep the selected track's list available, including when its device chain is empty.
        trackDevices = track.createDeviceBank(BANK_SIZE);
        siblings = anchor.createSiblingsDeviceBank(BANK_SIZE);
        observeForVerification(trackDevices);
        observeForVerification(siblings);
        siblings.exists().markInterested();
        if (siblings.isSubscribed()) {
            siblings.unsubscribe();
        }
    }

    CompletableFuture<InsertionResult> insert(DeviceInsertion request, boolean right, boolean collapse) {
        if (pending != null) {
            return CompletableFuture.completedFuture(InsertionResult.BUSY);
        }
        String trackId = track.channelId().get();
        if (trackId.isBlank()) {
            return CompletableFuture.completedFuture(InsertionResult.TARGET_UNAVAILABLE);
        }
        var operation = new Operation(request, trackId, right, collapse, right ? siblings : trackDevices);
        pending = operation;
        progress(operation);
        return operation.reply;
    }

    void stop() {
        if (pending != null) {
            complete(pending, pending.unverified());
        }
    }

    private void progress(Operation operation) {
        if (pending != operation) {
            return;
        }
        try {
            if (System.nanoTime() - operation.deadline >= 0 || !track.exists().get()
                || !operation.trackId.equals(track.channelId().get())) {
                complete(operation, operation.unverified());
            } else if (operation.before == null) {
                prepareAndInsert(operation);
            } else if (!operation.right || (anchor.exists().get() && anchor.isPinned().get()
                && anchor.position().get() == operation.index - 1)) {
                verifyInsertion(operation);
            }
            if (pending == operation) {
                host.scheduleTask(() -> progress(operation), POLL_INTERVAL_MS);
            }
        } catch (RuntimeException e) {
            finish(operation, () -> operation.reply.completeExceptionally(e));
        }
    }

    private void prepareAndInsert(Operation operation) {
        if (operation.right) {
            if (!operation.pinRequested && !anchor.isPinned().get()) {
                operation.pinRequested = true;
                anchor.selectDevice(selection);
                anchor.isPinned().set(true);
                return;
            }
            if (!anchor.exists().get() || !anchor.isPinned().get() || !anchorIsSelection.get()) {
                return;
            }
            // Wait for the previous sibling list to detach from the old anchor.
            if (!operation.subscribed) {
                if (!operation.bank.exists().get()) {
                    operation.subscribed = true;
                    operation.bank.subscribe();
                }
                return;
            }
            if (!operation.bank.exists().get()) {
                return;
            }
        }
        if (operation.bank.itemCount().get() >= operation.bank.getSizeOfBank()) {
            complete(operation, InsertionResult.CHAIN_TOO_LARGE);
            return;
        }
        List<DeviceState> before = snapshot(operation.bank);
        if (before == null) {
            return;
        }
        int index = operation.right ? anchor.position().get() + 1 : before.size();
        if (operation.right && (index <= 0 || index > before.size())) {
            return;
        }
        operation.index = index;
        operation.before = before;
        operation.request.insert().accept(operation.right
            ? anchor.afterDeviceInsertionPoint() : track.endOfDeviceChainInsertionPoint());
    }

    private void verifyInsertion(Operation operation) {
        if (operation.right && !operation.bank.exists().get()) {
            return;
        }
        List<DeviceState> devices = snapshot(operation.bank);
        int index = operation.index;
        if (devices == null || devices.size() != operation.before.size() + 1) {
            return;
        }
        if (operation.after == null) {
            // Identify the new slot by the insertion point and the unchanged neighbors, even for duplicate IDs.
            if (devices.subList(0, index).equals(operation.before.subList(0, index))
                && devices.subList(index + 1, devices.size())
                    .equals(operation.before.subList(index, operation.before.size()))) {
                if (operation.collapse) {
                    operation.after = devices;
                    operation.bank.getItemAt(index).isExpanded().set(false);
                } else {
                    complete(operation, operation.right ? InsertionResult.RIGHT_INSERTED : InsertionResult.END_INSERTED);
                }
            }
        } else if (operation.after.equals(devices) && !operation.bank.getItemAt(index).isExpanded().get()) {
            complete(operation, operation.right ? InsertionResult.RIGHT_COLLAPSED : InsertionResult.END_COLLAPSED);
        }
    }

    private void complete(Operation operation, InsertionResult result) {
        finish(operation, () -> operation.reply.complete(result));
    }

    private void finish(Operation operation, Runnable reply) {
        pending = null;
        try {
            try {
                if (operation.subscribed) {
                    operation.bank.unsubscribe();
                }
            } finally {
                if (operation.pinRequested) {
                    anchor.isPinned().set(false);
                }
            }
            reply.run();
        } catch (RuntimeException e) {
            operation.reply.completeExceptionally(e);
        }
    }

    private static void observeForVerification(DeviceBank bank) {
        observe(bank);
        for (int index = 0; index < bank.getSizeOfBank(); index++) {
            bank.getItemAt(index).isExpanded().markInterested();
        }
    }
}
