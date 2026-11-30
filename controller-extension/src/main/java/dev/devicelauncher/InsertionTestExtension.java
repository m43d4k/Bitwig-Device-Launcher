package dev.devicelauncher;

import java.io.IOException;
import java.util.UUID;

import com.bitwig.extension.controller.ControllerExtension;
import com.bitwig.extension.controller.api.ControllerHost;
import com.bitwig.extension.controller.api.CursorDeviceFollowMode;
import com.bitwig.extension.controller.api.CursorTrack;
import com.bitwig.extension.controller.api.InsertionPoint;
import com.bitwig.extension.controller.api.PinnableCursorDevice;
import com.bitwig.extension.controller.api.SettableEnumValue;

public final class InsertionTestExtension extends ControllerExtension {
    private static final UUID EQ_PLUS_ID = UUID.fromString("e4815188-ba6f-4d14-bcfc-2dcb8f778ccb");
    private static final DeviceInsertion EQ_PLUS = new DeviceInsertion(
        "EQ+", null, target -> target.insertBitwigDevice(EQ_PLUS_ID));
    private static final String CATEGORY = "Insertion Test";
    private static final String END = "End";
    private static final String RIGHT = "Right";
    private static final long REQUEST_INTERVAL_MS = 100;

    enum InsertionResult {
        RIGHT, END, NO_TRACK, PINNED
    }

    private LocalCommandServer server;

    InsertionTestExtension(InsertionTestDefinition definition, ControllerHost host) {
        super(definition, host);
    }

    @Override
    public void init() {
        var host = getHost();
        CursorTrack track = host.createCursorTrack("insertion-track", "Insertion Track", 0, 0, true);
        PinnableCursorDevice device = track.createCursorDevice(
            "insertion-device", "Insertion Device", 0, CursorDeviceFollowMode.FOLLOW_SELECTION);
        track.exists().markInterested();
        track.isPinned().markInterested();
        track.name().markInterested();
        device.exists().markInterested();
        device.isPinned().markInterested();
        device.name().markInterested();

        var settings = host.getPreferences();
        SettableEnumValue position = settings.getEnumSetting(
            "Position", CATEGORY, new String[] {END, RIGHT}, END);
        position.markInterested();
        settings.getSignalSetting("Test Device", CATEGORY, "Insert EQ+")
            .addSignalObserver(() -> insertDevice(EQ_PLUS, track, device, position.get()));

        var masterDevices = new MasterDeviceControl(host.createMasterTrack(0));
        var chain = new ChainControl(host, track, device);
        try {
            server = new LocalCommandServer(LocalCommandServer.PORT,
                request -> insertDevice(request, track, device, position.get()),
                masterDevices::set, masterDevices::toggle, chain);
            host.println("External commands listening on 127.0.0.1:" + server.port());
            scheduleRequests(server, chain);
        } catch (IOException e) {
            report("External commands unavailable on 127.0.0.1:" + LocalCommandServer.PORT + " | " + e.getMessage());
        }
    }

    private void scheduleRequests(LocalCommandServer activeServer, ChainControl chain) {
        getHost().scheduleTask(() -> {
            if (server == activeServer) {
                chain.tick();
                activeServer.processPendingRequest();
                scheduleRequests(activeServer, chain);
            }
        }, REQUEST_INTERVAL_MS);
    }

    private InsertionResult insertDevice(
        DeviceInsertion request, CursorTrack track, PinnableCursorDevice device, String defaultPosition
    ) {
        if (!track.exists().get()) {
            report("Skipped: no selected track");
            return InsertionResult.NO_TRACK;
        }

        String position = request.position() == null ? defaultPosition : request.position();
        boolean right = RIGHT.equals(position);
        if (track.isPinned().get() || (right && device.isPinned().get())) {
            report("Skipped: unpin the track or device cursor");
            return InsertionResult.PINNED;
        }

        boolean deviceSelected = device.exists().get();
        String trackName = track.name().get();
        String selection = deviceSelected ? device.name().get() : "(no device)";
        boolean insertAfterDevice = right && deviceSelected;
        InsertionPoint target = insertAfterDevice
            ? device.afterDeviceInsertionPoint()
            : track.endOfDeviceChainInsertionPoint();
        request.insert().accept(target);

        String destination = insertAfterDevice ? RIGHT : END;
        report("%s requested [%s -> %s] | track: %s | device: %s | result unverified"
            .formatted(request.label(), position, destination, trackName, selection));
        return insertAfterDevice ? InsertionResult.RIGHT : InsertionResult.END;
    }

    private void report(String message) {
        getHost().println(message);
    }

    @Override
    public void exit() {
        if (server != null) {
            server.close();
            server = null;
        }
    }

    @Override
    public void flush() {
    }
}
