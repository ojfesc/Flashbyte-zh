enum DiscoveredDeviceType { phone, laptop }

class DiscoveredDevice {
  const DiscoveredDevice({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.type,
  });

  final String id;
  final String name;
  final String address;
  final int port;
  final DiscoveredDeviceType type;
}
