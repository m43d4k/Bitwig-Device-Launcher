package dev.devicelauncher;

import com.bitwig.extension.controller.api.Mixer;
import com.bitwig.extension.controller.api.SettableBooleanValue;

final class MixViewControl {
    private final SettableBooleanValue devicesVisible;
    private final SettableBooleanValue sendsVisible;
    private final SettableBooleanValue returnsVisible;

    MixViewControl(Mixer mixer, SettableBooleanValue returnsVisible) {
        devicesVisible = mixer.isDeviceSectionVisible();
        sendsVisible = mixer.isSendSectionVisible();
        // The mixer and arranger share the project's FX track visibility setting.
        this.returnsVisible = returnsVisible;
        sendsVisible.markInterested();
        returnsVisible.markInterested();
    }

    void toggleDeviceSection() {
        devicesVisible.toggle();
    }

    void toggleSendsAndReturns() {
        boolean show = !(sendsVisible.get() && returnsVisible.get());
        sendsVisible.set(show);
        returnsVisible.set(show);
    }
}
