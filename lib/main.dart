import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

void main() => runApp(const GpsMancheApp());

class GpsMancheApp extends StatelessWidget {
  const GpsMancheApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Adressage Libre Manche',
      theme: ThemeData(colorSchemeSeed: Colors.blue, useMaterial3: true),
      home: const MapScreen(),
      debugShowCheckedModeBanner: false,
    );
  }
}

class MapScreen extends StatefulWidget {
  const MapScreen({super.key});

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  final MapController _controller = MapController();
  final TextEditingController _search = TextEditingController();
  LatLng? _selected;
  LatLng? _position;
  List<LatLng> _route = [];
  bool _routing = false;
  int _routeRequest = 0;
  final FocusNode _searchFocus = FocusNode();
  String _message = 'Recherchez une adresse dans la Manche.';
  bool _busy = false;
  Timer? _timer;
  int _request = 0;
  bool _suggesting = false;
  String? _suggestionStatus;
  http.Client _addressClient = http.Client();
  void _cancelAddressRequest() {
    _addressClient.close();
    _addressClient = http.Client();
  }
  List<Map<String, dynamic>> _suggestions = [];
  Future<List<dynamic>>? _banFallback;
  http.Client? _banClient;
  List<dynamic> _visibleBan = [];
  Timer? _banTimer;
  bool _banEnabled = true;
  bool _orthoEnabled = false;

  // Load the bundled fallback only if a live BAN request actually fails.
  Future<List<dynamic>> _loadBanFallback() async {
    try {
      final raw = await rootBundle.loadString('assets/ban_manche.json');
      return (jsonDecode(raw) as Map<String, dynamic>)['labels'] as List<dynamic>;
    } catch (_) {
      return [];
    }
  }

  int _banRequest = 0;
  final Map<String, List<dynamic>> _banCache = {};
  final Map<String, DateTime> _banCacheTimes = {};

  // BAN WFS: request address points in the visible map area, not the
  // geocoding search endpoint. Retain bundled labels as an offline fallback.
  void _updateBan(LatLng center, double zoom) {
    _banTimer?.cancel();
    final requestId = ++_banRequest;
    _banClient?.close();
    _banClient = null;
    if (!_banEnabled || zoom < 13) {
      if (_visibleBan.isNotEmpty) setState(() => _visibleBan = []);
      return;
    }
    _banTimer = Timer(const Duration(milliseconds: 650), () async {
      if (!mounted || requestId != _banRequest) return;
      final span = 360.0 / (1 << zoom.floor()) * 1.7;
      final latSpan = span * 0.65;
      final minLat = center.latitude - latSpan;
      final maxLat = center.latitude + latSpan;
      final minLon = center.longitude - span;
      final maxLon = center.longitude + span;
      final cacheKey =
          '${(center.latitude * 100).round()}:${(center.longitude * 100).round()}:${zoom.floor()}';
      final cachedAt = _banCacheTimes[cacheKey];
      List<dynamic>? labels = cachedAt != null &&
              DateTime.now().difference(cachedAt) < const Duration(minutes: 2)
          ? _banCache[cacheKey] : null;
      if (labels == null) {
        try {
          final uri = Uri.https('data.geopf.fr', '/wfs/ows', {
            'SERVICE': 'WFS',
            'VERSION': '2.0.0',
            'REQUEST': 'GetFeature',
            'TYPENAMES': 'BAN.DATA.GOUV:ban',
            'SRSNAME': 'CRS:84',
            'BBOX': '$minLon,$minLat,$maxLon,$maxLat,CRS:84',
            'COUNT': '1500',
            'OUTPUTFORMAT': 'application/json',
          });
          final client = http.Client();
          _banClient = client;
          late final http.Response response;
          try {
            response = await client.get(uri).timeout(const Duration(seconds: 8));
          } finally {
            client.close();
            if (identical(_banClient, client)) _banClient = null;
          }
          if (!mounted || requestId != _banRequest) return;
          if (response.statusCode != 200) throw StateError('BAN WFS HTTP');
          final data = jsonDecode(response.body) as Map<String, dynamic>;
          final features = data['features'] as List<dynamic>? ?? [];
          final byName = <String, List<dynamic>>{};
          for (final raw in features) {
            final feature = raw as Map<String, dynamic>;
            final props =
                feature['properties'] as Map<String, dynamic>? ?? {};
            final geometry =
                feature['geometry'] as Map<String, dynamic>? ?? {};
            final coords = geometry['coordinates'];
            if (coords is! List || coords.length < 2 ||
                coords[0] is! num || coords[1] is! num) continue;
            final name = (props['nom_voie'] ?? props['voie'] ??
                    props['nomVoie'] ?? props['nom_voie_lieu_dit'] ?? '')
                .toString().trim();
            if (name.isEmpty) continue;
            final lat = (coords[1] as num).toDouble();
            final lon = (coords[0] as num).toDouble();
            final key = '$name|${(lat * 300).round()}|${(lon * 300).round()}';
            byName.putIfAbsent(key, () => [lat, lon, name]);
            if (byName.length >= 110) break;
          }
          if (byName.isEmpty) throw StateError('No BAN street labels');
          labels = byName.values.toList();
          if (_banCache.length >= 24) {
            final oldest = _banCache.keys.first;
            _banCache.remove(oldest);
            _banCacheTimes.remove(oldest);
          }
          _banCache[cacheKey] = labels;
          _banCacheTimes[cacheKey] = DateTime.now();
        } catch (_) {
          // Do not leave the map empty if the live service is unavailable.
          if (!mounted || requestId != _banRequest) return;
          final fallback = await (_banFallback ??= _loadBanFallback());
          if (!mounted || requestId != _banRequest) return;
          final seen = <String>{};
          labels = [];
          for (final raw in fallback) {
            final row = raw as List<dynamic>;
            final lat = (row[0] as num).toDouble();
            final lon = (row[1] as num).toDouble();
            if (lat < minLat || lat > maxLat ||
                lon < minLon || lon > maxLon) continue;
            final name = row[2].toString();
            final key = '$name|${(lat * 300).round()}|${(lon * 300).round()}';
            if (seen.add(key)) labels.add(row);
            if (labels.length >= 110) break;
          }
        }
      }
      if (mounted && requestId == _banRequest && _banEnabled) {
        setState(() => _visibleBan = labels!);
      }
    });
  }

  Uri _addressUri(String query, int limit) =>
      Uri.https('data.geopf.fr', '/geocodage/search', {
        'q': query,
        'index': 'address',
        'depcode': '50',
        'autocomplete': '1',
        'limit': '$limit',
      });

  bool _inManche(Map<String, dynamic> feature) {
    final p = feature['properties'] as Map<String, dynamic>? ?? {};
    return (p['citycode'] ?? '').toString().startsWith('50') ||
        (p['postcode'] ?? '').toString().startsWith('50');
  }

  void _suggest(String query) {
    _timer?.cancel();
    _cancelAddressRequest();
    final id = ++_request;
    final value = query.trim().replaceAll(RegExp(r'\s+'), ' ');
    final words = value.split(' ').where((word) => word.length >= 2).length;
    final limit = words <= 1 ? 12 : (words <= 3 ? 8 : 5);
    setState(() {
      _suggestions = [];
      _suggestionStatus = null;
      _suggesting = value.length >= 2;
      _busy = false;
    });
    if (value.length < 2) return;
    _timer = Timer(const Duration(milliseconds: 150), () async {
      try {
        final response = await _addressClient
            .get(_addressUri(value, limit))
            .timeout(const Duration(seconds: 6));
        if (!mounted || id != _request) return;
        if (response.statusCode != 200) throw StateError('BAN HTTP');
        final features = (jsonDecode(response.body) as Map<String, dynamic>)['features']
            as List<dynamic>? ?? [];
        final seen = <String>{};
        final matches = features.cast<Map<String, dynamic>>().where((feature) {
          if (!_inManche(feature)) return false;
          final p = feature['properties'] as Map<String, dynamic>? ?? {};
          final label = (p['label'] ?? '').toString();
          return label.isNotEmpty && seen.add(label.toLowerCase());
        }).take(limit).toList();
        setState(() {
          _suggestions = matches;
          _suggesting = false;
          _suggestionStatus = matches.isEmpty ? 'Aucune adresse correspondante.' : null;
        });
      } catch (_) {
        if (mounted && id == _request) setState(() {
          _suggesting = false;
          _suggestionStatus = 'Recherche indisponible. Réessayez.';
        });
      }
    });
  }

  void _clearAddress() {
    _timer?.cancel();
    _cancelAddressRequest();
    ++_request;
    ++_routeRequest;
    setState(() {
      _search.clear();
      _selected = null;
      _route = [];
      _suggestions = [];
      _suggesting = false;
      _suggestionStatus = null;
      _busy = false;
      _routing = false;
      _message = 'Recherchez une adresse dans la Manche.';
    });
    _searchFocus.requestFocus();
  }

  void _selectSuggestion(Map<String, dynamic> feature) {
    final p = feature['properties'] as Map<String, dynamic>? ?? {};
    final coords = (feature['geometry'] as Map<String, dynamic>)['coordinates']
        as List<dynamic>;
    final point = LatLng((coords[1] as num).toDouble(), (coords[0] as num).toDouble());
    _timer?.cancel();
    _cancelAddressRequest();
    ++_request;
    setState(() {
      _search.text = (p['label'] ?? '').toString();
      _selected = point;
      _route = [];
      _suggestions = [];
      _suggesting = false;
      _suggestionStatus = null;
      _busy = false;
      _message = _search.text;
    });
    FocusScope.of(context).unfocus();
    _controller.move(point, 16);
  }


  Future<void> _findAddress() async {
    final query = _search.text.trim();
    if (query.isEmpty) return;
    _timer?.cancel();
    _cancelAddressRequest();
    final id = ++_request;
    setState(() {
      _busy = true;
      _suggesting = false;
      _suggestionStatus = null;
      _suggestions = [];
    });
    try {
      final response = await _addressClient.get(_addressUri(query, 5)).timeout(const Duration(seconds: 12));
      if (!mounted || id != _request) return;
      if (response.statusCode != 200) {
        throw Exception('Service de recherche indisponible');
      }
      final decoded = jsonDecode(response.body) as Map<String, dynamic>;
      final features = decoded['features'] as List<dynamic>? ?? [];
      Map<String, dynamic>? match;
      for (final item in features) {
        final candidate = item as Map<String, dynamic>;
        final props = candidate['properties'] as Map<String, dynamic>? ?? {};
        final postcode = (props['postcode'] ?? '').toString();
        final citycode = (props['citycode'] ?? '').toString();
        if (citycode.startsWith('50') || postcode.startsWith('50')) {
          match = candidate;
          break;
        }
      }
      if (match == null) {
        setState(() => _message = 'Aucune adresse trouvée dans la Manche.');
        return;
      }
      final geometry = match['geometry'] as Map<String, dynamic>;
      final coords = geometry['coordinates'] as List<dynamic>;
      final point = LatLng((coords[1] as num).toDouble(), (coords[0] as num).toDouble());
      final props = match['properties'] as Map<String, dynamic>;
      setState(() {
        _selected = point;
        _route = [];
        _message = (props['label'] ?? 'Adresse trouvée').toString();
      });
      _controller.move(point, 16);
    } catch (_) {
      if (mounted && id == _request) setState(() => _message = 'Recherche impossible. Vérifiez la connexion.');
    } finally {
      if (mounted && id == _request) setState(() => _busy = false);
    }
  }

  Future<void> _locate() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        setState(() => _message = 'Activez la localisation du téléphone.');
        return;
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        setState(() => _message = 'Autorisation GPS refusée.');
        return;
      }
      Position p = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.best),
      );
      // Refuse an obviously coarse first fix and wait briefly for a better one.
      if (p.accuracy > 50) {
        setState(() => _message = 'Position imprécise (${p.accuracy.round()} m). Recherche GPS en cours…');
        try {
          p = await Geolocator.getPositionStream(
            locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.best,
              distanceFilter: 0,
            ),
          ).firstWhere((fix) => fix.accuracy <= 50)
              .timeout(const Duration(seconds: 15));
        } catch (_) {
          if (mounted) setState(() => _message =
              'Position encore imprécise. Réessayez dans quelques secondes.');
          return;
        }
      }
      final point = LatLng(p.latitude, p.longitude);
      setState(() {
        _position = point;
        _message = 'Position GPS : précision estimée ±${p.accuracy.round()} m.';
      });
      _controller.move(point, 15);
    } catch (_) {
      setState(() => _message = 'Impossible de lire la position GPS.');
    }
  }


  Future<void> _calculateRoute() async {
    if (_selected == null) {
      setState(() => _message = 'Choisissez une destination.');
      return;
    }
    if (_position == null) {
      setState(() => _message = 'Localisez-vous avec le bouton GPS avant de calculer le trajet.');
      return;
    }
    if (_routing) return;
    final routeId = ++_routeRequest;
    setState(() => _routing = true);
    try {
      final start = _position!;
      final end = _selected!;
      // Public OSRM demo endpoint: prototype only, not a production SLA.
      final coordinates =
          '${start.longitude},${start.latitude};${end.longitude},${end.latitude}';
      final uri = Uri.https('router.project-osrm.org',
          '/route/v1/driving/$coordinates',
          {'overview': 'full', 'geometries': 'geojson', 'steps': 'false'});
      final response = await http.get(uri).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) throw Exception('HTTP');
      final payload = jsonDecode(response.body) as Map<String, dynamic>;
      final routes = payload['routes'] as List<dynamic>? ?? [];
      if (payload['code'] != 'Ok' || routes.isEmpty) throw Exception('No route');
      final route = routes.first as Map<String, dynamic>;
      final geometry = route['geometry'] as Map<String, dynamic>;
      final coordinatesList = geometry['coordinates'] as List<dynamic>;
      final points = coordinatesList.map((raw) {
        final xy = raw as List<dynamic>;
        return LatLng((xy[1] as num).toDouble(), (xy[0] as num).toDouble());
      }).toList();
      if (!mounted || routeId != _routeRequest || points.isEmpty) return;
      final distanceKm = (route['distance'] as num).toDouble() / 1000;
      final minutes = ((route['duration'] as num).toDouble() / 60).round();
      setState(() {
        _route = points;
        _message = 'Trajet estimé : ${distanceKm.toStringAsFixed(1)} km, environ $minutes min. Sans guidage.';
      });
      _controller.fitCamera(CameraFit.coordinates(
        coordinates: points,
        padding: const EdgeInsets.all(36),
      ));
    } catch (_) {
      if (mounted && routeId == _routeRequest) setState(() {
        _route = [];
        _message = 'Itinéraire indisponible. Vérifiez la connexion et réessayez.';
      });
    } finally {
      if (mounted && routeId == _routeRequest) setState(() => _routing = false);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _banTimer?.cancel();
    ++_banRequest;
    _banClient?.close();
    _addressClient.close();
    _searchFocus.dispose();
    _search.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Adressage Libre Manche'),
        actions: [
          PopupMenuButton<bool>(
            tooltip: 'Changer le fond de plan',
            icon: Icon(_orthoEnabled ? Icons.satellite_alt : Icons.map_outlined),
            onSelected: (ortho) => setState(() => _orthoEnabled = ortho),
            itemBuilder: (context) => [
              CheckedPopupMenuItem<bool>(
                value: false,
                checked: !_orthoEnabled,
                child: const Text('OpenStreetMap'),
              ),
              CheckedPopupMenuItem<bool>(
                value: true,
                checked: _orthoEnabled,
                child: const Text('Orthophoto IGN'),
              ),
            ],
          ),
          IconButton(
            tooltip: _banEnabled ? 'Masquer les noms BAN' : 'Afficher les noms BAN',
            icon: Icon(_banEnabled ? Icons.layers : Icons.layers_clear),
            onPressed: () {
              setState(() {
                _banEnabled = !_banEnabled;
                if (!_banEnabled) {
                  _visibleBan = [];
                  _banTimer?.cancel();
                  ++_banRequest;
                  _banClient?.close();
                  _banClient = null;
                }
              });
              if (_banEnabled) {
                final camera = _controller.camera;
                _updateBan(camera.center, camera.zoom);
              }
            },
          ),
        ],
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(children: [
            Expanded(child: TextField(
              controller: _search,
              focusNode: _searchFocus,
              onChanged: _suggest,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _findAddress(),
              decoration: InputDecoration(
                labelText: 'Adresse ou lieu dans la Manche',
                border: const OutlineInputBorder(),
                suffixIcon: _search.text.isNotEmpty
                    ? IconButton(
                        tooltip: 'Effacer l’adresse',
                        icon: const Icon(Icons.close),
                        onPressed: _clearAddress,
                      )
                    : null,
              ),
            )),
            IconButton(
              onPressed: _busy ? null : _findAddress,
              icon: const Icon(Icons.search),
              tooltip: 'Rechercher',
            ),
            IconButton(
              onPressed: _locate,
              icon: const Icon(Icons.my_location),
              tooltip: 'Ma position',
            ),
          ]),
        ),
        if (_selected != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: FilledButton.icon(
              onPressed: _routing ? null : _calculateRoute,
              icon: const Icon(Icons.directions_car),
              label: Text(_routing ? 'Calcul du trajet…' : 'Y aller'),
            ),
          ),
        if (_suggesting)
          const LinearProgressIndicator(minHeight: 2),
        if (_suggestionStatus != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Text(_suggestionStatus!),
          ),
        if (_suggestions.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: _suggestions.length,
              itemBuilder: (context, index) {
                final feature = _suggestions[index];
                final p = feature['properties'] as Map<String, dynamic>? ?? {};
                return ListTile(
                  dense: true,
                  leading: const Icon(Icons.place_outlined),
                  title: Text((p['label'] ?? 'Adresse').toString()),
                  onTap: () => _selectSuggestion(feature),
                );
              },
            ),
          ),
        Expanded(child: FlutterMap(
          mapController: _controller,
          options: MapOptions(
            initialCenter: const LatLng(49.116, -1.09),
            initialZoom: 11,
            onPositionChanged: (camera, _) => _updateBan(camera.center, camera.zoom),
          ),
          children: [
            if (_orthoEnabled)
              TileLayer(
                key: const ValueKey('ign-ortho'),
                urlTemplate: 'https://data.geopf.fr/wmts?SERVICE=WMTS&VERSION=1.0.0&REQUEST=GetTile&LAYER=ORTHOIMAGERY.ORTHOPHOTOS&STYLE=normal&TILEMATRIXSET=PM&FORMAT=image/jpeg&TILEMATRIX={z}&TILECOL={x}&TILEROW={y}',
                maxNativeZoom: 19,
                userAgentPackageName: 'fr.gpsmanche.app',
              )
            else
              TileLayer(
                key: const ValueKey('osm'),
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'fr.gpsmanche.app',
              ),
            if (_banEnabled && _visibleBan.isNotEmpty)
              MarkerLayer(markers: [
                for (final item in _visibleBan)
                  Marker(
                    point: LatLng((item[0] as num).toDouble(), (item[1] as num).toDouble()),
                    width: 156,
                    height: 28,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          decoration: BoxDecoration(
                            color: const Color(0xFF2E7D32).withOpacity(0.94),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            item[2].toString(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                    ),
                  ),
              ]),
            if (_route.isNotEmpty)
              PolylineLayer(polylines: [
                Polyline(points: _route, strokeWidth: 5, color: Colors.blue),
              ]),
            MarkerLayer(markers: [
              if (_selected != null)
                Marker(point: _selected!, width: 44, height: 44,
                  child: const Icon(Icons.place, size: 42, color: Colors.red)),
              if (_position != null)
                Marker(point: _position!, width: 32, height: 32,
                  child: const Icon(Icons.my_location, size: 30, color: Colors.blue)),
            ]),
            RichAttributionWidget(
              key: ValueKey(_orthoEnabled),
              attributions: [
                if (_orthoEnabled)
                  const TextSourceAttribution('© IGN – BD ORTHO® – Licence ouverte Etalab 2.0')
                else
                  const TextSourceAttribution('© OpenStreetMap contributors'),
              ],
            ),
          ],
        )),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(_message, maxLines: 2, overflow: TextOverflow.ellipsis),
        ),
      ]),
    );
  }
}
