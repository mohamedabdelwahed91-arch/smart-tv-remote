import 'package:http/http.dart' as http;

import '../models/remote_command.dart';
import 'tv_driver.dart';

/// مشغل DLNA / UPnP العام (SOAP XML فوق HTTP)
/// يعمل كدعم احتياطي لشاشات هاير وتوشيبا السمارت الاقتصادية التي تعمل بنظام Linux غير Android/VIDAA
/// ويتيح التحكم الفعلي في مستوى الصوت، كتم الصوت، وتشغيل/إيقاف الوسائط عبر الشبكة.
class DlnaUpnpDriver extends TvDriver {
  int _cachedVolume = 25;
  bool _isMuted = false;

  DlnaUpnpDriver(super.device);

  @override
  Future<void> connect() async {
    updateState(TvConnectionState.connecting);
    if (device.upnpRenderingControlUrl == null &&
        device.upnpAvTransportUrl == null) {
      updateState(
        TvConnectionState.error,
        error:
            'هذه الشاشة لم تعلن عن عنوان تحكم UPnP. استخدم البحث التلقائي لاكتشاف رابط التحكم الخاص بها.',
      );
      return;
    }

    await _syncCurrentVolume();
    updateState(TvConnectionState.connected);
  }

  Future<void> _syncCurrentVolume() async {
    final url = device.upnpRenderingControlUrl;
    if (url == null) return;

    const body = '''
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:GetVolume xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1">
      <InstanceID>0</InstanceID>
      <Channel>Master</Channel>
    </u:GetVolume>
  </s:Body>
</s:Envelope>''';

    try {
      final resp = await http
          .post(
            Uri.parse(url),
            headers: {
              'Content-Type': 'text/xml; charset="utf-8"',
              'SOAPAction':
                  '"urn:schemas-upnp-org:service:RenderingControl:1#GetVolume"',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 3));

      if (resp.statusCode == 200) {
        final match = RegExp(r'<CurrentVolume>(\d+)</CurrentVolume>')
            .firstMatch(resp.body);
        if (match != null) {
          _cachedVolume = int.tryParse(match.group(1)!) ?? _cachedVolume;
        }
      }
    } catch (_) {}
  }

  @override
  Future<void> sendKey(RemoteKey key) async {
    switch (key) {
      case RemoteKey.volUp:
        _cachedVolume = (_cachedVolume + 3).clamp(0, 100);
        await _setVolume(_cachedVolume);
        break;
      case RemoteKey.volDown:
        _cachedVolume = (_cachedVolume - 3).clamp(0, 100);
        await _setVolume(_cachedVolume);
        break;
      case RemoteKey.mute:
        _isMuted = !_isMuted;
        await _setMute(_isMuted);
        break;
      case RemoteKey.play:
      case RemoteKey.playPause:
        await _sendAvTransportAction('Play', '<Speed>1</Speed>');
        break;
      case RemoteKey.pause:
        await _sendAvTransportAction('Pause', '');
        break;
      case RemoteKey.stop:
        await _sendAvTransportAction('Stop', '');
        break;
      default:
        // بقية أزرار القوائم الداخلية غير مدعومة في معيار UPnP العام
        break;
    }
  }

  Future<void> _setVolume(int volume) async {
    final url = device.upnpRenderingControlUrl;
    if (url == null) return;

    final body = '''
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:SetVolume xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1">
      <InstanceID>0</InstanceID>
      <Channel>Master</Channel>
      <DesiredVolume>$volume</DesiredVolume>
    </u:SetVolume>
  </s:Body>
</s:Envelope>''';

    try {
      await http
          .post(
            Uri.parse(url),
            headers: {
              'Content-Type': 'text/xml; charset="utf-8"',
              'SOAPAction':
                  '"urn:schemas-upnp-org:service:RenderingControl:1#SetVolume"',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> _setMute(bool mute) async {
    final url = device.upnpRenderingControlUrl;
    if (url == null) return;

    final val = mute ? 1 : 0;
    final body = '''
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:SetMute xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1">
      <InstanceID>0</InstanceID>
      <Channel>Master</Channel>
      <DesiredMute>$val</DesiredMute>
    </u:SetMute>
  </s:Body>
</s:Envelope>''';

    try {
      await http
          .post(
            Uri.parse(url),
            headers: {
              'Content-Type': 'text/xml; charset="utf-8"',
              'SOAPAction':
                  '"urn:schemas-upnp-org:service:RenderingControl:1#SetMute"',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> _sendAvTransportAction(String action, String extraArgs) async {
    final url = device.upnpAvTransportUrl;
    if (url == null) return;

    final body = '''
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:$action xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
      <InstanceID>0</InstanceID>
      $extraArgs
    </u:$action>
  </s:Body>
</s:Envelope>''';

    try {
      await http
          .post(
            Uri.parse(url),
            headers: {
              'Content-Type': 'text/xml; charset="utf-8"',
              'SOAPAction':
                  '"urn:schemas-upnp-org:service:AVTransport:1#$action"',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  @override
  Future<void> disconnect() async {
    if (state != TvConnectionState.disconnected) {
      updateState(TvConnectionState.disconnected);
    }
  }
}
