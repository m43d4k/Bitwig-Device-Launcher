package dev.devicelauncher;

import java.util.ArrayList;
import java.util.List;

import com.bitwig.extension.controller.api.Device;
import com.bitwig.extension.controller.api.DeviceBank;

final class DeviceBankSnapshot {
    private DeviceBankSnapshot() {}

    record DeviceState(String name, String type, boolean plugin) {}

    static void observe(DeviceBank bank) {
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

    static List<DeviceState> snapshot(DeviceBank bank) {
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
