package dev.devicelauncher;

import static dev.devicelauncher.DeviceBankSnapshot.observe;
import static dev.devicelauncher.DeviceBankSnapshot.snapshot;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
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
    static final long MAX_STEP_MILLIS = 4_500;
    private static final long WINDOW_OBSERVATION_NANOS = TimeUnit.MILLISECONDS.toNanos(1_000);
    private static final long WINDOW_TIMEOUT_NANOS = TimeUnit.MILLISECONDS.toNanos(1_250);

    record Step(DeviceInsertion request, boolean collapse, boolean hideWindow) {}
    record Failure(String stage, String reason, boolean requested, int confirmed) {}
    record Report(List<InsertionResult> results, Failure failure) {
        static Report beforeInsertion(InsertionResult result, String stage, String reason) {
            return new Report(List.of(result), new Failure(stage, reason, false, 0));
        }
    }

    private enum Phase {
        TARGET, INSERTION, COLLAPSE, WINDOW
    }

    private static final class Operation {
        final List<Step> steps;
        final String trackId;
        final boolean right;
        final DeviceBank bank;
        final CompletableFuture<Report> reply = new CompletableFuture<>();
        final List<InsertionResult> results = new ArrayList<>();
        Phase phase = Phase.TARGET;
        long deadline = System.nanoTime() + TIMEOUT_NANOS;
        long observeWindowsUntil;
        boolean pinRequested;
        boolean subscribed;
        boolean insertionRequested;
        int confirmedInsertions;
        String targetWait = "target_not_ready";
        int firstIndex;
        List<DeviceState> chain;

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
            return switch (phase) {
                case TARGET -> InsertionResult.TARGET_UNAVAILABLE;
                case INSERTION -> InsertionResult.INSERTION_UNVERIFIED;
                case COLLAPSE -> InsertionResult.COLLAPSE_UNVERIFIED;
                case WINDOW -> InsertionResult.WINDOW_HIDE_UNVERIFIED;
            };
        }

        String waitingFor() {
            return switch (phase) {
                case TARGET -> targetWait;
                case INSERTION -> "insertion_readback_unconfirmed";
                case COLLAPSE -> "collapse_readback_unconfirmed";
                case WINDOW -> "window_readback_unconfirmed";
            };
        }
    }

    private final ControllerHost host;
    private final CursorTrack track;
    private final PinnableCursorDevice selection;
    private final PinnableCursorDevice anchor;
    private final DeviceBank trackDevices;
    private final DeviceBank siblings;
    private final BooleanValue firstSiblingExists;
    private final List<BooleanValue> anchorAtSiblingPosition;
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
        // Keep the selected track's list available, including when its device chain is empty.
        trackDevices = track.createDeviceBank(BANK_SIZE);
        siblings = anchor.createSiblingsDeviceBank(BANK_SIZE);
        observeForVerification(trackDevices);
        observeForVerification(siblings);
        firstSiblingExists = siblings.getItemAt(0).exists();
        anchorAtSiblingPosition = new ArrayList<>(siblings.getSizeOfBank());
        for (int index = 0; index < siblings.getSizeOfBank(); index++) {
            var matchesAnchor = anchor.createEqualsValue(siblings.getItemAt(index));
            matchesAnchor.markInterested();
            anchorAtSiblingPosition.add(matchesAnchor);
        }
        if (siblings.isSubscribed()) {
            siblings.unsubscribe();
        }
    }

    CompletableFuture<Report> insert(DeviceInsertion request, boolean right, boolean collapse) {
        return insertBatch(List.of(new Step(request, collapse, false)), right);
    }

    CompletableFuture<Report> insertBatch(List<Step> steps, boolean right) {
        if (pending != null) {
            return CompletableFuture.completedFuture(Report.beforeInsertion(InsertionResult.BUSY, "target", "controller_busy"));
        }
        String trackId = track.channelId().get();
        if (trackId.isBlank()) {
            return CompletableFuture.completedFuture(
                Report.beforeInsertion(InsertionResult.TARGET_UNAVAILABLE, "target", "track_id_unavailable"));
        }
        var operation = new Operation(steps, trackId, right, right ? siblings : trackDevices);
        pending = operation;
        progress(operation);
        return operation.reply;
    }

    void stop() {
        if (pending != null) {
            fail(pending, pending.unverified(), "extension_stopped");
        }
    }

    private void progress(Operation operation) {
        if (pending != operation) {
            return;
        }
        try {
            boolean sameTrack = track.exists().get() && operation.trackId.equals(track.channelId().get());
            long now = System.nanoTime();
            boolean windowPhase = operation.phase == Phase.WINDOW;
            boolean ready = sameTrack && (operation.phase == Phase.TARGET || sameAnchor(operation));
            if (!sameTrack || (windowPhase ? !ready : now - operation.deadline >= 0)) {
                String reason = !sameTrack ? "track_changed" : !ready ? "anchor_unavailable" : operation.waitingFor();
                fail(operation, operation.unverified(), reason);
            } else if (ready) {
                switch (operation.phase) {
                    case TARGET -> prepareAndInsert(operation);
                    case INSERTION -> verifyInsertion(operation);
                    case COLLAPSE -> verifyCollapse(operation);
                    case WINDOW -> closeWindow(operation, now);
                }
            }
            if (pending == operation) {
                host.scheduleTask(() -> progress(operation), POLL_INTERVAL_MS);
            }
        } catch (RuntimeException e) {
            host.println("Insertion " + operation.phase + " failed: " + e);
            fail(operation, operation.unverified(), "controller_operation_failed");
        }
    }

    private boolean sameAnchor(Operation operation) {
        return !operation.right || (anchor.exists().get() && anchor.isPinned().get()
            && firstSiblingExists.get() && anchorAtSiblingPosition.get(operation.firstIndex - 1).get());
    }

    private void prepareAndInsert(Operation operation) {
        if (operation.right) {
            if (!operation.pinRequested) {
                operation.targetWait = "previous_anchor_release_pending";
                if (!anchor.isPinned().get()) {
                    operation.targetWait = "anchor_pin_pending";
                    operation.pinRequested = true;
                    anchor.selectDevice(selection);
                    anchor.isPinned().set(true);
                }
                return;
            }
            if (!anchor.exists().get() || !anchor.isPinned().get()) {
                operation.targetWait = "anchor_pin_pending";
                return;
            }
            // The bank can still exist after its previous device entries have detached.
            if (!operation.subscribed) {
                operation.targetWait = "sibling_bank_detach_pending";
                if (!firstSiblingExists.get()) {
                    operation.targetWait = "sibling_bank_attach_pending";
                    operation.subscribed = true;
                    operation.bank.subscribe();
                }
                return;
            }
            if (!firstSiblingExists.get()) {
                operation.targetWait = "sibling_bank_attach_pending";
                return;
            }
        }
        if (operation.bank.itemCount().get() > operation.bank.getSizeOfBank() - operation.steps.size()) {
            fail(operation, InsertionResult.CHAIN_TOO_LARGE, "chain_capacity_exceeded");
            return;
        }
        List<DeviceState> before = snapshot(operation.bank);
        if (before == null) {
            operation.targetWait = "chain_snapshot_unavailable";
            return;
        }
        int index = operation.right ? insertionIndexAfterAnchor(before.size()) : before.size();
        if (index < 0) {
            operation.targetWait = "anchor_not_in_sibling_bank";
            return;
        }

        operation.firstIndex = index;
        operation.chain = before;
        insertNext(operation);
    }

    private int insertionIndexAfterAnchor(int count) {
        for (int index = 0; index < count; index++) {
            if (anchorAtSiblingPosition.get(index).get()) {
                return index + 1;
            }
        }
        return -1;
    }

    private void insertNext(Operation operation) {
        operation.phase = Phase.INSERTION;
        operation.insertionRequested = false;
        var target = track.endOfDeviceChainInsertionPoint();
        if (operation.right) {
            var previous = operation.results.isEmpty() ? anchor : operation.bank.getItemAt(operation.index() - 1);
            target = previous.afterDeviceInsertionPoint();
        }
        operation.insertionRequested = true;
        operation.step().request().insert().accept(target);
    }

    private void verifyInsertion(Operation operation) {
        List<DeviceState> devices = snapshot(operation.bank);
        int index = operation.index();
        if (devices == null || devices.size() != operation.chain.size() + 1) {
            return;
        }
        // Identify the new slot by the insertion point and the unchanged neighbors, even for duplicate IDs.
        if (!devices.subList(0, index).equals(operation.chain.subList(0, index))
            || !devices.subList(index + 1, devices.size())
                .equals(operation.chain.subList(index, operation.chain.size()))) {
            return;
        }

        operation.chain = devices;
        operation.confirmedInsertions++;
        if (operation.step().collapse()) {
            operation.phase = Phase.COLLAPSE;
            operation.bank.getItemAt(index).isExpanded().set(false);
        } else {
            startWindowVerification(operation);
        }
    }

    private void verifyCollapse(Operation operation) {
        if (operation.chain.equals(snapshot(operation.bank))
            && !operation.bank.getItemAt(operation.index()).isExpanded().get()) {
            startWindowVerification(operation);
        }
    }

    private void startWindowVerification(Operation operation) {
        if (operation.step().hideWindow() && operation.chain.get(operation.index()).plugin()) {
            operation.phase = Phase.WINDOW;
            long now = System.nanoTime();
            operation.observeWindowsUntil = now + WINDOW_OBSERVATION_NANOS;
            operation.deadline = now + WINDOW_TIMEOUT_NANOS;
            closeWindow(operation, now);
        } else {
            advance(operation);
        }
    }

    private void closeWindow(Operation operation, long now) {
        boolean expired = now - operation.deadline >= 0;
        if (!operation.chain.equals(snapshot(operation.bank))) {
            if (expired) {
                fail(operation, InsertionResult.WINDOW_HIDE_UNVERIFIED, "chain_snapshot_changed");
            }
            return;
        }

        var window = operation.bank.getItemAt(operation.index()).isWindowOpen();
        if (window.get()) {
            window.set(false);
            if (expired) {
                fail(operation, InsertionResult.WINDOW_HIDE_UNVERIFIED, "window_still_open");
            }
        } else if (now - operation.observeWindowsUntil >= 0) {
            advance(operation);
        }
    }

    private void advance(Operation operation) {
        operation.results.add(confirmedResult(operation));
        if (operation.results.size() == operation.steps.size()) {
            complete(operation, null);
        } else {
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

    private void fail(Operation operation, InsertionResult result, String reason) {
        var failure = new Failure(operation.phase.name().toLowerCase(Locale.ROOT), reason,
            operation.insertionRequested, operation.confirmedInsertions);
        operation.results.add(result);
        complete(operation, failure);
    }

    private void complete(Operation operation, Failure failure) {
        finish(operation, () -> operation.reply.complete(new Report(List.copyOf(operation.results), failure)));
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
