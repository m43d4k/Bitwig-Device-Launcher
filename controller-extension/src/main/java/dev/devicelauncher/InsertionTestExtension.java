package dev.devicelauncher;

import java.io.IOException;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;

import com.bitwig.extension.controller.ControllerExtension;
import com.bitwig.extension.controller.api.Application;
import com.bitwig.extension.controller.api.ControllerHost;
import com.bitwig.extension.controller.api.CursorDeviceFollowMode;
import com.bitwig.extension.controller.api.CursorTrack;
import com.bitwig.extension.controller.api.InsertionPoint;
import com.bitwig.extension.controller.api.PinnableCursorDevice;
import com.bitwig.extension.controller.api.SettableEnumValue;

import dev.devicelauncher.VerifiedInsertion.Report;
import dev.devicelauncher.VerifiedInsertion.Step;

public final class InsertionTestExtension extends ControllerExtension {
    private static final UUID EQ_PLUS_ID = UUID.fromString("e4815188-ba6f-4d14-bcfc-2dcb8f778ccb");
    private static final DeviceInsertion EQ_PLUS = new DeviceInsertion(
        "EQ+", null, target -> target.insertBitwigDevice(EQ_PLUS_ID));
    private static final String CATEGORY = "Insertion Test";
    private static final String END = "End";
    private static final String RIGHT = "Right";

    enum InsertionResult {
        RIGHT, END, RIGHT_INSERTED, END_INSERTED, RIGHT_COLLAPSED, END_COLLAPSED, NO_TRACK, PINNED,
        TARGET_UNAVAILABLE, CHAIN_TOO_LARGE, INSERTION_UNVERIFIED, COLLAPSE_UNVERIFIED, WINDOW_HIDE_UNVERIFIED, BUSY
    }

    private LocalCommandServer server;
    private ChainControl chain;
    private MasterDeviceControl masterDevices;
    private VerifiedInsertion verifiedInsertion;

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

        masterDevices = new MasterDeviceControl(host, host.createMasterTrack(0));
        chain = new ChainControl(host, track, device);
        verifiedInsertion = new VerifiedInsertion(host, track, device);
        var mixView = new MixViewControl(host.createMixer(Application.PANEL_LAYOUT_MIX),
            host.createArranger().areEffectTracksVisible());
        try {
            server = new LocalCommandServer(LocalCommandServer.PORT,
                request -> insertDevice(request, track, device, position.get()),
                (request, collapse) -> insertVerifiedDevice(request, track, device, position.get(), collapse),
                steps -> insertBatch(steps, track, device, position.get()),
                masterDevices::set, masterDevices::toggle, chain, mixView,
                task -> host.scheduleTask(task, 0));
            host.println("External commands listening on 127.0.0.1:" + server.port());
        } catch (IOException e) {
            report("External commands unavailable on 127.0.0.1:" + LocalCommandServer.PORT + " | " + e.getMessage());
        }
    }

    private InsertionResult insertDevice(
        DeviceInsertion request, CursorTrack track, PinnableCursorDevice device, String defaultPosition
    ) {
        String position = request.position() == null ? defaultPosition : request.position();
        InsertionResult destination = destination(track, device, position);
        if (destination != InsertionResult.RIGHT && destination != InsertionResult.END) {
            report(destination == InsertionResult.NO_TRACK ? "Skipped: no selected track"
                : "Skipped: unpin the track or device cursor");
            return destination;
        }

        boolean deviceSelected = device.exists().get();
        String trackName = track.name().get();
        String selection = deviceSelected ? device.name().get() : "(no device)";
        InsertionPoint target = destination == InsertionResult.RIGHT
            ? device.afterDeviceInsertionPoint()
            : track.endOfDeviceChainInsertionPoint();
        request.insert().accept(target);

        report("%s requested [%s -> %s] | track: %s | device: %s | result unverified"
            .formatted(request.label(), position, destination == InsertionResult.RIGHT ? RIGHT : END, trackName, selection));
        return destination;
    }

    private CompletableFuture<Report> insertVerifiedDevice(
        DeviceInsertion request, CursorTrack track, PinnableCursorDevice device, String defaultPosition, boolean collapse
    ) {
        String position = request.position() == null ? defaultPosition : request.position();
        InsertionResult destination = destination(track, device, position);
        return switch (destination) {
            case RIGHT, END -> verifiedInsertion.insert(request, destination == InsertionResult.RIGHT, collapse);
            default -> CompletableFuture.completedFuture(rejectedDestination(destination));
        };
    }

    private CompletableFuture<Report> insertBatch(
        List<Step> steps, CursorTrack track, PinnableCursorDevice device, String defaultPosition
    ) {
        String position = steps.getFirst().request().position();
        InsertionResult destination = destination(track, device, position == null ? defaultPosition : position);
        if (destination != InsertionResult.RIGHT && destination != InsertionResult.END) {
            return CompletableFuture.completedFuture(rejectedDestination(destination));
        }
        return verifiedInsertion.insertBatch(steps, destination == InsertionResult.RIGHT);
    }

    private static Report rejectedDestination(InsertionResult result) {
        return Report.beforeInsertion(result, "target", result == InsertionResult.NO_TRACK
            ? "no_selected_track" : "cursor_pinned");
    }

    private static InsertionResult destination(CursorTrack track, PinnableCursorDevice device, String position) {
        if (!track.exists().get()) {
            return InsertionResult.NO_TRACK;
        }
        boolean right = RIGHT.equals(position);
        if (track.isPinned().get() || (right && device.isPinned().get())) {
            return InsertionResult.PINNED;
        }
        return right && device.exists().get() ? InsertionResult.RIGHT : InsertionResult.END;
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
        if (chain != null) {
            chain.stop();
            chain = null;
        }
        if (masterDevices != null) {
            masterDevices.stop();
            masterDevices = null;
        }
        if (verifiedInsertion != null) {
            verifiedInsertion.stop();
            verifiedInsertion = null;
        }
    }

    @Override
    public void flush() {
    }
}
