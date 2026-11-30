package dev.devicelauncher;

import java.util.function.Consumer;

import com.bitwig.extension.controller.api.Device;
import com.bitwig.extension.controller.api.DeviceBank;
import com.bitwig.extension.controller.api.MasterTrack;

final class MasterDeviceControl {
    private static final int BANK_SIZE = 128;

    enum Result {
        ACCEPTED, NOT_FOUND, AMBIGUOUS, CHAIN_UNAVAILABLE, CHAIN_TOO_LARGE
    }

    private final MasterTrack master;
    private final DeviceBank devices;

    MasterDeviceControl(MasterTrack master) {
        this.master = master;
        devices = master.createDeviceBank(BANK_SIZE);
        devices.setSkipDisabledItems(false);
        master.exists().markInterested();
        devices.itemCount().markInterested();
        for (int index = 0; index < devices.getSizeOfBank(); index++) {
            Device device = devices.getItemAt(index);
            device.exists().markInterested();
            device.isPlugin().markInterested();
            device.name().markInterested();
            device.isWindowOpen().markInterested();
        }
    }

    Result set(DeviceSet request) {
        return applyToMatchingPlugin(request.name(), device -> setState(device, request.enabled(), request.windowOpen()));
    }

    Result toggle(String name) {
        return applyToMatchingPlugin(name, device -> {
            boolean open = !device.isWindowOpen().get();
            setState(device, open, open);
        });
    }

    private Result applyToMatchingPlugin(String name, Consumer<Device> action) {
        if (!master.exists().get()) {
            return Result.CHAIN_UNAVAILABLE;
        }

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
            if (device.isPlugin().get() && name.equals(device.name().get())) {
                if (target != null) {
                    return Result.AMBIGUOUS;
                }
                target = device;
            }
        }
        if (target == null) {
            return Result.NOT_FOUND;
        }
        action.accept(target);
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
