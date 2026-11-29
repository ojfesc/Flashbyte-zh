import 'package:flutter_test/flutter_test.dart';
import 'package:flashbyte/models/discovered_device.dart';

void main() {
  group('DiscoveredDevice Model', () {
    test('creates DiscoveredDevice with valid attributes', () {
      const device = DiscoveredDevice(
        id: 'test-uuid-1234',
        name: 'Brave-Falcon',
        address: '192.168.1.50',
        port: 8050,
        type: DiscoveredDeviceType.laptop,
      );

      expect(device.id, equals('test-uuid-1234'));
      expect(device.name, equals('Brave-Falcon'));
      expect(device.address, equals('192.168.1.50'));
      expect(device.port, equals(8050));
      expect(device.type, equals(DiscoveredDeviceType.laptop));
    });

    test('supports phone device type', () {
      const phoneDevice = DiscoveredDevice(
        id: 'phone-001',
        name: 'Swift-Phone',
        address: '192.168.1.100',
        port: 8050,
        type: DiscoveredDeviceType.phone,
      );

      expect(phoneDevice.type, equals(DiscoveredDeviceType.phone));
    });
  });
}
