package dev.devicelauncher;

record DeviceSet(String name, Boolean enabled, Boolean windowOpen) {
    static DeviceSet parse(String name, String enabled, String window) {
        validateName(name);

        Boolean enabledValue = switch (enabled) {
            case null -> null;
            case "on" -> true;
            case "off" -> false;
            default -> throw new IllegalArgumentException("invalid_enabled_state");
        };
        Boolean windowValue = switch (window) {
            case null -> null;
            case "show" -> true;
            case "hide" -> false;
            default -> throw new IllegalArgumentException("invalid_window_state");
        };
        if (enabledValue == null && windowValue == null) {
            throw new IllegalArgumentException("missing_device_state");
        }
        return new DeviceSet(name, enabledValue, windowValue);
    }

    static void validateName(String name) {
        if (name.isBlank() || name.codePoints().anyMatch(Character::isISOControl)) {
            throw new IllegalArgumentException("invalid_device_name");
        }
    }
}
