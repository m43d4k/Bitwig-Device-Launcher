package dev.devicelauncher;

import static dev.devicelauncher.DeviceBankSnapshot.observe;
import static dev.devicelauncher.DeviceBankSnapshot.snapshot;

import java.util.ArrayList;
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
    static final int BANK_SIZE = 129;
    private static final int POLL_INTERVAL_MS = 25;
    private static final long TIMEOUT_NANOS = TimeUnit.MILLISECONDS.toNanos(3_000);
    private static final long WINDOW_OBSERVATION_NANOS = TimeUnit.MILLISECONDS.toNanos(1_000);
    private static final long WINDOW_TIMEOUT_NANOS = TimeUnit.MILLISECONDS.toNanos(1_250);

    record Step(DeviceInsertion request, boolean collapse, boolean hideWindow) {}

    private static final class Operation {
        final List<Step> steps;
        final String trackId;
        final boolean right;
        final DeviceBank bank;
        final CompletableFuture<List<InsertionResult>> reply = new CompletableFuture<>();
        final List<InsertionResult> results = new ArrayList<>();
        final List<Integer> windows = new ArrayList<>();
        long deadline = System.nanoTime() + TIMEOUT_NANOS;
        long observeWindowsUntil;
        boolean pinRequested;
        boolean subscribed;
        boolean closingWindows;
        int firstIndex;
        List<DeviceState> before;
        List<DeviceState> after;
        List<DeviceState> verifiedChain;

        Operation(List<Step> steps, String trackId, boolean right, DeviceBank bank) {
            this.steps = steps;
            this.trackId = trackId;
            this.right = right;
            this.bank = bank;
        }

        int index() {
            return firstIndex + results.size();
        }

        Step step() {
            return steps.get(results.size());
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
        return insertBatch(List.of(new Step(request, collapse, false)), right)
            .thenApply(List::getFirst);
    }

    CompletableFuture<List<InsertionResult>> insertBatch(List<Step> steps, boolean right) {
        if (pending != null) {
            return CompletableFuture.completedFuture(List.of(InsertionResult.BUSY));
        }
        String trackId = track.channelId().get();
        if (trackId.isBlank()) {
            return CompletableFuture.completedFuture(List.of(InsertionResult.TARGET_UNAVAILABLE));
        }
        var operation = new Operation(steps, trackId, right, right ? siblings : trackDevices);
        pending = operation;
        progress(operation);
        return operation.reply;
    }

    void stop() {
        if (pending != null) {
            if (!pending.closingWindows) {
                pending.results.add(pending.unverified());
            }
            markWindowsUnverified(pending, pending.windows);
            complete(pending);
        }
    }

    private void progress(Operation operation) {
        if (pending != operation) {
            return;
        }
        try {
            boolean sameTrack = track.exists().get() && operation.trackId.equals(track.channelId().get());
            if (operation.closingWindows) {
                closeWindows(operation, sameTrack);
            } else if (!sameTrack || System.nanoTime() - operation.deadline >= 0) {
                stopInserting(operation, operation.unverified());
            } else if (operation.before == null) {
                prepareAndInsert(operation);
            } else if (sameAnchor(operation)) {
                verifyInsertion(operation);
            }
            if (pending == operation) {
                host.scheduleTask(() -> progress(operation), POLL_INTERVAL_MS);
            }
        } catch (RuntimeException e) {
            finish(operation, () -> operation.reply.completeExceptionally(e));
        }
    }

    private boolean sameAnchor(Operation operation) {
        return !operation.right || (anchor.exists().get() && anchor.isPinned().get()
            && anchor.position().get() == operation.firstIndex - 1 && operation.bank.exists().get());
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
        if (operation.bank.itemCount().get() > operation.bank.getSizeOfBank() - operation.steps.size()) {
            stopInserting(operation, InsertionResult.CHAIN_TOO_LARGE);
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

        operation.firstIndex = index;
        operation.before = before;
        insertNext(operation);
    }

    private void insertNext(Operation operation) {
        var target = track.endOfDeviceChainInsertionPoint();
        if (operation.right) {
            var previous = operation.results.isEmpty() ? anchor : operation.bank.getItemAt(operation.index() - 1);
            target = previous.afterDeviceInsertionPoint();
        }
        operation.step().request().insert().accept(target);
    }

    private void verifyInsertion(Operation operation) {
        List<DeviceState> devices = snapshot(operation.bank);
        int index = operation.index();
        if (devices == null || devices.size() != operation.before.size() + 1) {
            return;
        }
        var device = operation.bank.getItemAt(index);
        if (operation.after == null) {
            // Identify the new slot by the insertion point and the unchanged neighbors, even for duplicate IDs.
            if (!devices.subList(0, index).equals(operation.before.subList(0, index))
                || !devices.subList(index + 1, devices.size())
                    .equals(operation.before.subList(index, operation.before.size()))) {
                return;
            }
            operation.after = devices;
            operation.verifiedChain = devices;
            if (operation.step().hideWindow() && devices.get(index).plugin()) {
                operation.windows.add(index);
            }
            if (operation.step().collapse()) {
                device.isExpanded().set(false);
                return;
            }
        } else if (!operation.after.equals(devices) || device.isExpanded().get()) {
            return;
        }

        operation.results.add(confirmedResult(operation));
        if (operation.results.size() == operation.steps.size()) {
            startClosingWindows(operation);
        } else {
            operation.before = devices;
            operation.after = null;
            operation.deadline = System.nanoTime() + TIMEOUT_NANOS;
            insertNext(operation);
        }
    }

    private InsertionResult confirmedResult(Operation operation) {
        if (operation.step().collapse()) {
            return operation.right ? InsertionResult.RIGHT_COLLAPSED : InsertionResult.END_COLLAPSED;
        }
        return operation.right ? InsertionResult.RIGHT_INSERTED : InsertionResult.END_INSERTED;
    }

    private void stopInserting(Operation operation, InsertionResult result) {
        operation.results.add(result);
        startClosingWindows(operation);
    }

    private void startClosingWindows(Operation operation) {
        if (operation.windows.isEmpty()) {
            complete(operation);
            return;
        }
        operation.closingWindows = true;
        long now = System.nanoTime();
        operation.observeWindowsUntil = now + WINDOW_OBSERVATION_NANOS;
        operation.deadline = now + WINDOW_TIMEOUT_NANOS;
    }

    private void closeWindows(Operation operation, boolean sameTrack) {
        long now = System.nanoTime();
        if (!sameTrack || !sameAnchor(operation)) {
            markWindowsUnverified(operation, operation.windows);
            complete(operation);
            return;
        }
        if (!operation.verifiedChain.equals(snapshot(operation.bank))) {
            if (now - operation.deadline >= 0) {
                markWindowsUnverified(operation, operation.windows);
                complete(operation);
            }
            return;
        }

        var openWindows = new ArrayList<Integer>();
        for (int index : operation.windows) {
            var window = operation.bank.getItemAt(index).isWindowOpen();
            if (window.get()) {
                openWindows.add(index);
                window.set(false);
            }
        }
        if (now - operation.deadline >= 0) {
            markWindowsUnverified(operation, openWindows);
            complete(operation);
        } else if (openWindows.isEmpty() && now - operation.observeWindowsUntil >= 0) {
            complete(operation);
        }
    }

    private static void markWindowsUnverified(Operation operation, List<Integer> windows) {
        for (int index : windows) {
            int stepIndex = index - operation.firstIndex;
            switch (operation.results.get(stepIndex)) {
                case RIGHT_INSERTED, END_INSERTED, RIGHT_COLLAPSED, END_COLLAPSED ->
                    operation.results.set(stepIndex, InsertionResult.WINDOW_HIDE_UNVERIFIED);
                default -> { }
            }
        }
    }

    private void complete(Operation operation) {
        finish(operation, () -> operation.reply.complete(List.copyOf(operation.results)));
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
            var device = bank.getItemAt(index);
            device.isExpanded().markInterested();
            device.isWindowOpen().markInterested();
        }
    }
}
