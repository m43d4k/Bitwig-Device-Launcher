package dev.devicelauncher;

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
        }
    }

    Result set(DeviceSet request) {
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

        if (Boolean.FALSE.equals(request.windowOpen())) {
            target.isWindowOpen().set(false);
        }
        if (request.enabled() != null) {
            target.isEnabled().set(request.enabled());
        }
        if (Boolean.TRUE.equals(request.windowOpen())) {
            target.isWindowOpen().set(true);
        }
        return Result.ACCEPTED;
    }
}
