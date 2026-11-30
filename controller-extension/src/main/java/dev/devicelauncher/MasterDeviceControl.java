package dev.devicelauncher;

import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

import com.bitwig.extension.controller.api.ControllerHost;
import com.bitwig.extension.controller.api.Device;
import com.bitwig.extension.controller.api.DeviceBank;
import com.bitwig.extension.controller.api.MasterTrack;

final class MasterDeviceControl {
    private static final int BANK_SIZE = 128;
    private static final long SNAPSHOT_TIMEOUT_MS = 750;

    enum Result {
        ACCEPTED, NOT_FOUND, AMBIGUOUS, CHAIN_UNAVAILABLE, CHAIN_TOO_LARGE, BUSY
    }

    private record Request(String name, Consumer<Device> action, long deadline, CompletableFuture<Result> reply) {}

    private final ControllerHost host;
    private final MasterTrack master;
    private final DeviceBank devices;
    private Request pending;
    private boolean subscribed;

    MasterDeviceControl(ControllerHost host, MasterTrack master) {
        this.host = host;
        this.master = master;
        devices = master.createDeviceBank(BANK_SIZE);
        devices.setSkipDisabledItems(false);
        devices.itemCount().markInterested();
        for (int index = 0; index < devices.getSizeOfBank(); index++) {
            Device device = devices.getItemAt(index);
            device.exists().markInterested();
            device.isPlugin().markInterested();
            device.name().markInterested();
            device.isWindowOpen().markInterested();
        }
        devices.exists().addValueObserver(this::bankChanged);
        master.exists().addValueObserver(exists -> {
            if (!exists) {
                if (pending != null) {
                    complete(pending, Result.CHAIN_UNAVAILABLE);
                } else {
                    unsubscribe();
                }
            }
        });
        if (master.isSubscribed()) {
            master.unsubscribe();
        }
    }

    CompletableFuture<Result> set(DeviceSet request) {
        return request(request.name(), device -> setState(device, request.enabled(), request.windowOpen()));
    }

    CompletableFuture<Result> toggle(String name) {
        return request(name, device -> {
            boolean open = !device.isWindowOpen().get();
            setState(device, open, open);
        });
    }

    private CompletableFuture<Result> request(String name, Consumer<Device> action) {
        if (pending != null) {
            return CompletableFuture.completedFuture(Result.BUSY);
        }
        if (!master.exists().get()) {
            return CompletableFuture.completedFuture(Result.CHAIN_UNAVAILABLE);
        }
        var request = new Request(name, action, System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(SNAPSHOT_TIMEOUT_MS),
            new CompletableFuture<>());
        pending = request;
        try {
            host.scheduleTask(() -> complete(request, Result.CHAIN_UNAVAILABLE), SNAPSHOT_TIMEOUT_MS);
            subscribeWhenDetached();
        } catch (RuntimeException e) {
            fail(request, e);
        }
        return request.reply();
    }

    private void subscribeWhenDetached() {
        if (pending != null && !subscribed && !devices.exists().get()) {
            master.subscribe();
            subscribed = true;
        }
    }

    private void bankChanged(boolean attached) {
        Request request = pending;
        try {
            if (!attached) {
                subscribeWhenDetached();
            } else if (subscribed) {
                if (request == null) {
                    unsubscribe();
                } else {
                    // Let Bitwig finish delivering this bank's value updates before reading them.
                    host.scheduleTask(() -> readSnapshot(request), 0);
                }
            }
        } catch (RuntimeException e) {
            if (request == null) {
                host.errorln("Could not release the master device bank: " + e);
            } else {
                fail(request, e);
            }
        }
    }

    private void readSnapshot(Request request) {
        if (pending != request || !devices.exists().get()) {
            return;
        }
        try {
            Result result = !master.exists().get() || System.nanoTime() - request.deadline() >= 0
                ? Result.CHAIN_UNAVAILABLE : applyToMatchingPlugin(request);
            complete(request, result);
        } catch (RuntimeException e) {
            fail(request, e);
        }
    }

    private void complete(Request request, Result result) {
        finish(request, () -> request.reply().complete(result));
    }

    private void fail(Request request, RuntimeException failure) {
        finish(request, () -> request.reply().completeExceptionally(failure));
    }

    private void finish(Request request, Runnable reply) {
        if (pending != request) {
            return;
        }
        pending = null;
        try {
            releaseSettledSubscription();
            reply.run();
        } catch (RuntimeException e) {
            request.reply().completeExceptionally(e);
        }
    }

    private void releaseSettledSubscription() {
        // Drain a late attach before detaching, so its notification cannot satisfy a later request.
        if (devices.exists().get() || !master.exists().get()) {
            unsubscribe();
        }
    }

    private void unsubscribe() {
        if (subscribed) {
            master.unsubscribe();
            subscribed = false;
        }
    }

    void stop() {
        Request request = pending;
        pending = null;
        try {
            unsubscribe();
        } finally {
            if (request != null) {
                request.reply().complete(Result.CHAIN_UNAVAILABLE);
            }
        }
    }

    private Result applyToMatchingPlugin(Request request) {
        int count = devices.itemCount().get();
        // A duplicate outside the bank would make it unsafe to act on a match inside it.
        if (count > devices.getSizeOfBank()) {
            return Result.CHAIN_TOO_LARGE;
        }

        Device target = null;
        for (int index = 0; index < count; index++) {
            Device device = devices.getItemAt(index);
            if (!device.exists().get()) {
                return Result.CHAIN_UNAVAILABLE;
            }
            if (device.isPlugin().get() && request.name().equals(device.name().get())) {
                if (target != null) {
                    return Result.AMBIGUOUS;
                }
                target = device;
            }
        }
        if (target == null) {
            return Result.NOT_FOUND;
        }
        request.action().accept(target);
        return Result.ACCEPTED;
    }

    private static void setState(Device device, Boolean enabled, Boolean windowOpen) {
        if (Boolean.FALSE.equals(windowOpen)) {
            device.isWindowOpen().set(false);
        }
        if (enabled != null) {
            device.isEnabled().set(enabled);
        }
        if (Boolean.TRUE.equals(windowOpen)) {
            device.isWindowOpen().set(true);
        }
    }
}
