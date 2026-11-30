import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  runApp(const SpeakerReceiverApp());
}

class SpeakerReceiverApp extends StatelessWidget {
  const SpeakerReceiverApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF121212),
        colorScheme: const ColorScheme.dark(primary: Color(0xFF00C853)),
      ),
      home: const ReceiverHomePage(),
    );
  }
}

class ReceiverHomePage extends StatefulWidget {
  const ReceiverHomePage({super.key});

  @override
  State<ReceiverHomePage> createState() => _ReceiverHomePageState();
}

class _ReceiverHomePageState extends State<ReceiverHomePage> {
  static const _pinStorageKey = 'fixed_pairing_pin';

  RTCPeerConnection? _pc;
  RTCDataChannel? _dc;
  MediaStream? _micStream;
  MediaStreamTrack? _micTrack;
  RTCRtpSender? _micSender;
  HttpClient? _listenClient;

  String _pairingCode = '';
  String _status = 'Fixed PIN load ho raha hai...';
  bool _isProcessing = false;
  bool _isConnected = false;
  bool _isMicOn = false;
  bool _isTogglingMic = false;

  @override
  void initState() {
    super.initState();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'pc_speaker_channel',
        channelName: 'Bytex Audio Receiver',
        channelDescription: 'PC audio ko background mein chalu rakhne ke liye',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    _initFixedPinAndListen();
  }

  String _generate6DigitCode() {
    final rand = Random.secure();
    return (100000 + rand.nextInt(900000)).toString();
  }

  // Starting jaisa full loud loudspeaker + original media sound
  Future<void> _enableLoudMediaAudio() async {
    if (Platform.isAndroid) {
      await Helper.setAndroidAudioConfiguration(AndroidAudioConfiguration.media);
    } else if (Platform.isIOS) {
      await Helper.setAppleAudioConfiguration(
        AppleAudioConfiguration(
          appleAudioCategory: AppleAudioCategory.playback,
          appleAudioCategoryOptions: {
            AppleAudioCategoryOption.allowBluetoothA2DP,
            AppleAudioCategoryOption.mixWithOthers,
          },
        ),
      );
    }
    await Helper.setSpeakerphoneOn(true);
  }

  // Sirf tab call hoga jab user Reverse Mic ON karega
  Future<void> _enableMicAudioMode() async {
    if (Platform.isAndroid) {
      await Helper.setAndroidAudioConfiguration(
        AndroidAudioConfiguration.communication,
      );
    } else if (Platform.isIOS) {
      await Helper.setAppleAudioConfiguration(
        AppleAudioConfiguration(
          appleAudioCategory: AppleAudioCategory.playAndRecord,
          appleAudioCategoryOptions: {
            AppleAudioCategoryOption.defaultToSpeaker,
            AppleAudioCategoryOption.allowBluetoothA2DP,
            AppleAudioCategoryOption.mixWithOthers,
          },
        ),
      );
    }
    await Helper.setSpeakerphoneOn(true);
  }

  Future<void> _initFixedPinAndListen({bool forceNew = false}) async {
    final prefs = await SharedPreferences.getInstance();
    String? savedPin = prefs.getString(_pinStorageKey);

    if (forceNew || savedPin == null || savedPin.length != 6) {
      savedPin = _generate6DigitCode();
      await prefs.setString(_pinStorageKey, savedPin);
    }

    await _resetAndListenOnCode(savedPin);
  }

  Future<void> _stopMicTracksOnly() async {
    if (_micTrack != null) {
      await _micTrack!.stop();
      _micTrack = null;
    }
    if (_micStream != null) {
      await _micStream!.dispose();
      _micStream = null;
    }
  }

  Future<void> _resetAndListenOnCode(String code) async {
    _stopListening();
    await _stopMicTracksOnly();
    _micSender = null;
    _dc = null;
    await _stopBackgroundAudio();
    await _pc?.close();
    _pc = null;

    if (!mounted) return;
    setState(() {
      _pairingCode = code;
      _isConnected = false;
      _isProcessing = false;
      _isMicOn = false;
      _isTogglingMic = false;
      _status = 'Ready! PC app se auto-connect ka wait ho raha hai.';
    });

    _listenForOffer(code);
  }

  Future<void> _startBackgroundAudio() async {
    await _enableLoudMediaAudio();
    if (Platform.isAndroid) {
      await FlutterForegroundTask.requestNotificationPermission();
      await FlutterForegroundTask.startService(
        notificationTitle: 'Bytex Audio Receiver',
        notificationText: 'PC ka audio play ho raha hai',
      );
    }
  }

  Future<void> _stopBackgroundAudio() async {
    if (Platform.isAndroid) {
      await FlutterForegroundTask.stopService();
    }
  }

  Future<void> _renegotiateOverDataChannel() async {
    if (_pc == null || _dc == null) return;
    final offer = await _pc!.createOffer();
    final tuned = RTCSessionDescription(
      _optimizeOpusSdp(offer.sdp ?? ''),
      offer.type,
    );
    await _pc!.setLocalDescription(tuned);
    await _dc!.send(
      RTCDataChannelMessage(jsonEncode({'type': 'offer', 'sdp': tuned.sdp})),
    );
  }

  Future<void> _toggleMic() async {
    if (_isTogglingMic || _pc == null) return;
    if (_dc == null || _dc!.state != RTCDataChannelState.RTCDataChannelOpen) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('PC app ko naye build par update karein.')),
      );
      return;
    }

    setState(() => _isTogglingMic = true);

    try {
      if (!_isMicOn) {
        // Reverse Mic ON: sirf abhi mic open hoga
        await _enableMicAudioMode();
        _micStream = await navigator.mediaDevices.getUserMedia({
          'audio': {
            'echoCancellation': true,
            'noiseSuppression': true,
            'autoGainControl': true,
          },
          'video': false,
        });
        final tracks = _micStream!.getAudioTracks();
        if (tracks.isEmpty) throw Exception('Mic track nahi mila');

        _micTrack = tracks.first;
        _micSender = await _pc!.addTrack(_micTrack!, _micStream!);
        await _renegotiateOverDataChannel();

        if (mounted) setState(() => _isMicOn = true);
      } else {
        // Reverse Mic OFF: mic band karke wapas full loud media sound lao
        if (_micSender != null) {
          await _pc!.removeTrack(_micSender!);
          _micSender = null;
        }
        await _stopMicTracksOnly();
        await _renegotiateOverDataChannel();
        await _enableLoudMediaAudio();

        if (mounted) setState(() => _isMicOn = false);
      }
    } catch (e) {
      await _stopMicTracksOnly();
      await _enableLoudMediaAudio();
      if (mounted) {
        setState(() => _isMicOn = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Mic error: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isTogglingMic = false);
    }
  }

  String _decompressSdp(String b64) {
    final bytes = base64Decode(b64.trim());
    final inflated = zlib.decode(bytes);
    return utf8.decode(inflated);
  }

  String _compressSdp(String sdp) {
    final deflated = zlib.encode(utf8.encode(sdp));
    return base64Encode(deflated);
  }

  String _optimizeOpusSdp(String sdp) {
    final lines = sdp.split('\r\n');
    String? opusPayload;
    final regex = RegExp(r'^a=rtpmap:(\d+) opus/48000/2', caseSensitive: false);
    for (final line in lines) {
      final match = regex.firstMatch(line);
      if (match != null) {
        opusPayload = match.group(1);
        break;
      }
    }
    if (opusPayload == null) return sdp;

    return lines.map((line) {
      if (line.startsWith('a=fmtp:$opusPayload ')) {
        return '$line;stereo=1;sprop-stereo=1;maxaveragebitrate=192000;usedtx=0;cbr=1';
      }
      return line;
    }).join('\r\n');
  }

  Future<void> _waitForIceGathering(RTCPeerConnection pc) async {
    if (pc.iceGatheringState ==
        RTCIceGatheringState.RTCIceGatheringStateComplete) {
      return;
    }
    final completer = Completer<void>();
    final timer = Timer(const Duration(seconds: 3), () {
      if (!completer.isCompleted) completer.complete();
    });
    pc.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !completer.isCompleted) {
        timer.cancel();
        completer.complete();
      }
    };
    await completer.future;
  }

  void _stopListening() {
    _listenClient?.close(force: true);
    _listenClient = null;
  }

  Future<void> _listenForOffer(String code) async {
    final topic = 'pcspeaker-v1-$code-offer';
    final uri = Uri.parse('https://ntfy.sh/$topic/json');

    try {
      _listenClient = HttpClient();
      final request = await _listenClient!.getUrl(uri);
      final response = await request.close();

      await for (final line
          in response.transform(utf8.decoder).transform(const LineSplitter())) {
        if (!mounted || code != _pairingCode) break;
        if (line.trim().isEmpty) continue;

        final data = jsonDecode(line);
        if (data['event'] == 'message' && data['message'] != null) {
          _stopListening();
          await _handleOffer(code, data['message'] as String);
          break;
        }
      }
    } catch (_) {
      if (mounted && !_isConnected && !_isProcessing && code == _pairingCode) {
        Future.delayed(const Duration(seconds: 3), () {
          if (mounted &&
              !_isConnected &&
              !_isProcessing &&
              code == _pairingCode) {
            _listenForOffer(code);
          }
        });
      }
    }
  }

  Future<void> _sendAnswer(String code, String compressedAnswer) async {
    final topic = 'pcspeaker-v1-$code-answer';
    final client = HttpClient();
    try {
      final request = await client.postUrl(Uri.parse('https://ntfy.sh/$topic'));
      request.write(compressedAnswer);
      await request.close();
    } finally {
      client.close();
    }
  }

  Future<void> _handleOffer(String code, String compressedOffer) async {
    if (_isProcessing) return;
    setState(() {
      _isProcessing = true;
      _status = 'PC mil gaya! Connect ho raha hai...';
    });

    try {
      await _enableLoudMediaAudio();
      final offerSdp = _decompressSdp(compressedOffer);

      _pc = await createPeerConnection({
        'iceServers': [
          {'urls': 'stun:stun.l.google.com:19302'},
        ],
      });

      // PC se aane wala control DataChannel (On-Demand Reverse Mic ke liye)
      _pc!.onDataChannel = (RTCDataChannel channel) {
        _dc = channel;
        _dc!.onMessage = (RTCDataChannelMessage message) async {
          try {
            final data = jsonDecode(message.text);
            if (data['type'] == 'answer' && data['sdp'] != null) {
              await _pc?.setRemoteDescription(
                RTCSessionDescription(data['sdp'] as String, 'answer'),
              );
              if (!_isMicOn) {
                await _enableLoudMediaAudio();
              }
            }
          } catch (_) {}
        };
      };

      _pc!.onConnectionState = (state) async {
        if (!mounted) return;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          await _startBackgroundAudio();
          setState(() {
            _isConnected = true;
            _isProcessing = false;
            _status = 'Connected! Full Volume Audio Live';
          });
        } else if (state ==
                RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          await _resetAndListenOnCode(_pairingCode);
        }
      };

      _pc!.onTrack = (event) async {
        if (event.track.kind == 'audio') {
          await _enableLoudMediaAudio();
        }
      };

      await _pc!.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer'));

      final answer = await _pc!.createAnswer();
      final tunedAnswer = RTCSessionDescription(
        _optimizeOpusSdp(answer.sdp ?? ''),
        answer.type,
      );
      await _pc!.setLocalDescription(tunedAnswer);
      await _waitForIceGathering(_pc!);

      final localDesc = await _pc!.getLocalDescription();
      final compressedAnswer = _compressSdp(localDesc!.sdp!);

      await _sendAnswer(code, compressedAnswer);
    } catch (e) {
      if (mounted) {
        await _resetAndListenOnCode(_pairingCode);
      }
    }
  }

  @override
  void dispose() {
    _stopListening();
    _stopMicTracksOnly();
    _stopBackgroundAudio();
    _pc?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final formattedCode = _pairingCode.length == 6
        ? '${_pairingCode.substring(0, 3)} ${_pairingCode.substring(3)}'
        : _pairingCode;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Bytex Audio Receiver'),
        backgroundColor: Colors.transparent,
        elevation: 0,
      ),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: _isConnected
                    ? const Color(0xFF1B5E20)
                    : const Color(0xFF1E1E1E),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                _status,
                textAlign: TextAlign.center,
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
              ),
            ),
            const Spacer(),
            if (_isConnected)
              Column(
                children: [
                  const Icon(
                    Icons.volume_up_rounded,
                    size: 96,
                    color: Color(0xFF00C853),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _isMicOn ? 'Reverse Mic Active' : 'Original Media Sound',
                    style: const TextStyle(fontSize: 17, color: Colors.white70),
                  ),
                  const SizedBox(height: 28),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _isMicOn
                          ? const Color(0xFF00C853)
                          : const Color(0xFF2C2C2C),
                      foregroundColor: _isMicOn ? Colors.black : Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 28,
                        vertical: 16,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(30),
                      ),
                    ),
                    onPressed: _isTogglingMic ? null : _toggleMic,
                    icon: Icon(_isMicOn ? Icons.mic : Icons.mic_off, size: 26),
                    label: Text(
                      _isTogglingMic
                          ? 'Switching...'
                          : (_isMicOn ? 'Reverse Mic: ON' : 'Reverse Mic: OFF'),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              )
            else
              Column(
                children: [
                  const Text(
                    'FIXED PAIRING PIN',
                    style: TextStyle(
                      fontSize: 13,
                      letterSpacing: 2,
                      color: Colors.white54,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 22,
                      horizontal: 28,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E1E1E),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: const Color(0xFF00C853).withOpacity(0.5),
                        width: 1.5,
                      ),
                    ),
                    child: Text(
                      formattedCode,
                      style: const TextStyle(
                        fontSize: 44,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 6,
                        color: Color(0xFF00C853),
                      ),
                    ),
                  ),
                  if (_isProcessing) ...[
                    const SizedBox(height: 20),
                    const CircularProgressIndicator(),
                  ],
                ],
              ),
            const Spacer(),
            if (!_isConnected)
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  side: const BorderSide(color: Colors.white24),
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: _isProcessing
                    ? null
                    : () => _initFixedPinAndListen(forceNew: true),
                icon: const Icon(Icons.refresh),
                label: const Text(
                  'Change Fixed PIN',
                  style: TextStyle(fontSize: 15),
                ),
              )
            else
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.redAccent,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: () => _resetAndListenOnCode(_pairingCode),
                child: const Text(
                  'Disconnect',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
          ],
        ),
      ),
    );
  }
}