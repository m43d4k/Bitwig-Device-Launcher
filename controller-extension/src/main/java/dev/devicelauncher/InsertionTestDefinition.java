package dev.devicelauncher;

import java.util.UUID;

import com.bitwig.extension.api.PlatformType;
import com.bitwig.extension.controller.AutoDetectionMidiPortNamesList;
import com.bitwig.extension.controller.ControllerExtensionDefinition;
import com.bitwig.extension.controller.api.ControllerHost;

public final class InsertionTestDefinition extends ControllerExtensionDefinition {
    @Override
    public String getName() {
        return "Device Launcher Insertion Test";
    }

    @Override
    public String getAuthor() {
        return "Device Launcher";
    }

    @Override
    public String getVersion() {
        return "0.6.2";
    }

    @Override
    public UUID getId() {
        return UUID.fromString("b331bec9-111d-4e31-a38e-31273b066e88");
    }

    @Override
    public String getHardwareVendor() {
        return "Device Launcher";
    }

    @Override
    public String getHardwareModel() {
        return "Insertion Test";
    }

    @Override
    public int getRequiredAPIVersion() {
        return 25;
    }

    @Override
    public int getNumMidiInPorts() {
        return 0;
    }

    @Override
    public int getNumMidiOutPorts() {
        return 0;
    }

    @Override
    public void listAutoDetectionMidiPortNames(AutoDetectionMidiPortNamesList list, PlatformType platform) {
    }

    @Override
    public InsertionTestExtension createInstance(ControllerHost host) {
        return new InsertionTestExtension(this, host);
    }
}
