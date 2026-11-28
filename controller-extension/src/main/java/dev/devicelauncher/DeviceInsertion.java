package dev.devicelauncher;

import java.nio.file.Path;
import java.util.UUID;
import java.util.function.Consumer;
import java.util.regex.Pattern;

import com.bitwig.extension.controller.api.InsertionPoint;

record DeviceInsertion(String label, String position, Consumer<InsertionPoint> insert) {
    private static final Pattern UUID_TEXT =
        Pattern.compile("[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}");
    private static final Pattern DECIMAL = Pattern.compile("-?[0-9]+");

    static DeviceInsertion parse(String format, String id, String position) {
        if (position != null && !position.equals("Right") && !position.equals("End")) {
            throw new IllegalArgumentException("invalid_position");
        }
        if (id.isBlank() || id.codePoints().anyMatch(Character::isISOControl)) {
            throw new IllegalArgumentException("invalid_device_id");
        }

        Consumer<InsertionPoint> action = switch (format) {
            case "bitwig-native" -> {
                if (!UUID_TEXT.matcher(id).matches()) {
                    throw new IllegalArgumentException("invalid_device_id");
                }
                UUID uuid = UUID.fromString(id);
                yield target -> target.insertBitwigDevice(uuid);
            }
            case "vst3" -> target -> target.insertVST3Device(id);
            case "clap" -> target -> target.insertCLAPDevice(id);
            case "vst2" -> {
                int vst2Id = parseVst2Id(id);
                yield target -> target.insertVST2Device(vst2Id);
            }
            case "bitwig-preset" -> {
                if (!id.endsWith(".bwpreset") || !Path.of(id).isAbsolute()) {
                    throw new IllegalArgumentException("invalid_preset_path");
                }
                yield target -> target.insertFile(id);
            }
            default -> throw new IllegalArgumentException("unsupported_format");
        };
        return new DeviceInsertion(id, position, action);
    }

    static boolean isNativeId(String id) {
        return UUID_TEXT.matcher(id).matches();
    }

    private static int parseVst2Id(String id) {
        if (DECIMAL.matcher(id).matches()) {
            try {
                long value = Long.parseLong(id);
                if (value >= Integer.MIN_VALUE && value <= 0xffff_ffffL) {
                    return (int) value;
                }
            } catch (NumberFormatException ignored) {
                // Out-of-range input has the same error as other invalid IDs.
            }
        }
        throw new IllegalArgumentException("invalid_device_id");
    }
}
