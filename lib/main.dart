import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_card_swiper/flutter_card_swiper.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:speech_to_text/speech_recognition_result.dart';

void main() {
  runApp(const SliderApp());
}

class SliderApp extends StatelessWidget {
  const SliderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Slider',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF11131A),
        useMaterial3: true,
      ),
      home: const PantallaPrincipal(),
    );
  }
}

enum Medio { imagen, video }

enum Seccion { revisar, paraBorrar, guardadas, favoritos }

enum Accion { guardar, eliminar, favorito, ampliar, cortar }

class PantallaPrincipal extends StatefulWidget {
  const PantallaPrincipal({super.key});

  @override
  State<PantallaPrincipal> createState() => _PantallaPrincipalState();
}

class _PantallaPrincipalState extends State<PantallaPrincipal> {
  static const int _ventana = 6;
  static const int _lote = 300;

  CardSwiperController _controlador = CardSwiperController();

  final Map<String, Uint8List> _imagenesCache = {};
  final Set<String> _pidiendo = {};

  // ----- Voz -----
  final SpeechToText _speech = SpeechToText();
  bool _vozActiva = false;
  String? _localeId;
  String _ultimoProcesado = '';
  Accion? _ultimaAccion;
  DateTime _ultimaHora = DateTime.fromMillisecondsSinceEpoch(0);

  bool _cargando = true;
  bool _sinPermiso = false;
  bool _ocupado = false;
  String? _progresoBorrado;

  bool _mostrarTutorial = false;

  Medio _medio = Medio.imagen;
  Seccion _seccion = Seccion.revisar;

  List<AssetEntity> _todas = [];
  List<AssetEntity> _pendientes = [];

  final Map<Medio, Set<String>> _borrar = {
    Medio.imagen: {},
    Medio.video: {},
  };
  final Map<Medio, Set<String>> _guardadas = {
    Medio.imagen: {},
    Medio.video: {},
  };
  final Map<Medio, Set<String>> _favoritos = {
    Medio.imagen: {},
    Medio.video: {},
  };

  int _indiceActual = 0;

  String _clave(String base, Medio m) =>
      'slider_${base}_${m == Medio.imagen ? 'img' : 'vid'}';

  @override
  void initState() {
    super.initState();
    _iniciar();
  }

  @override
  void dispose() {
    _controlador.dispose();
    _speech.cancel();
    super.dispose();
  }

  Future<void> _iniciar() async {
    final prefs = await SharedPreferences.getInstance();

    _mostrarTutorial = !(prefs.getBool('slider_tutorial_visto') ?? false);

    for (final m in Medio.values) {
      _borrar[m] =
          (prefs.getStringList(_clave('borrar', m)) ?? []).toSet();
      _guardadas[m] =
          (prefs.getStringList(_clave('guardadas', m)) ?? []).toSet();
      _favoritos[m] =
          (prefs.getStringList(_clave('favoritos', m)) ?? []).toSet();
    }

    final viejasGuardadas = prefs.getStringList('slider_guardadas');
    if (viejasGuardadas != null && viejasGuardadas.isNotEmpty) {
      _guardadas[Medio.imagen]!.addAll(viejasGuardadas);
      await prefs.remove('slider_guardadas');
    }
    final viejasBorrar = prefs.getStringList('slider_para_borrar');
    if (viejasBorrar != null && viejasBorrar.isNotEmpty) {
      _borrar[Medio.imagen]!.addAll(viejasBorrar);
      await prefs.remove('slider_para_borrar');
    }
    final viejasFav = prefs.getStringList('slider_favoritos');
    if (viejasFav != null && viejasFav.isNotEmpty) {
      _favoritos[Medio.imagen]!.addAll(viejasFav);
      await prefs.remove('slider_favoritos');
    }

    await _guardarEstado();
    await _cargarTodo();
  }

  Future<void> _guardarEstado() async {
    final prefs = await SharedPreferences.getInstance();
    for (final m in Medio.values) {
      await prefs.setStringList(_clave('borrar', m), _borrar[m]!.toList());
      await prefs.setStringList(
          _clave('guardadas', m), _guardadas[m]!.toList());
      await prefs.setStringList(
          _clave('favoritos', m), _favoritos[m]!.toList());
    }
  }

  Future<void> _cargarTodo() async {
    setState(() => _cargando = true);

    final permiso = await PhotoManager.requestPermissionExtend();
    if (!permiso.isAuth) {
      setState(() {
        _cargando = false;
        _sinPermiso = true;
      });
      return;
    }

    final albums = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      onlyAll: true,
    );

    if (albums.isEmpty) {
      setState(() {
        _cargando = false;
        _todas = [];
        _pendientes = [];
      });
      return;
    }

    final total = await albums[0].assetCountAsync;
    final todas = await albums[0].getAssetListRange(start: 0, end: total);

    if (!mounted) return;
    setState(() {
      _cargando = false;
      _todas = todas;
    });
    _recalcular();
  }

  bool _esDelMedio(AssetEntity a, Medio m) {
    if (m == Medio.video) return a.type == AssetType.video;
    return a.type == AssetType.image;
  }

  void _recalcular() {
    final decididos = <String>{}
      ..addAll(_borrar[_medio]!)
      ..addAll(_guardadas[_medio]!)
      ..addAll(_favoritos[_medio]!);

    setState(() {
      _pendientes = _todas
          .where((a) => _esDelMedio(a, _medio) && !decididos.contains(a.id))
          .toList();
      _controlador = CardSwiperController();
      _indiceActual = 0;
      _imagenesCache.clear();
    });
    _precargar();
  }

  void _precargar() {
    final hasta = (_indiceActual + _ventana).clamp(0, _pendientes.length);
    for (var i = _indiceActual; i < hasta; i++) {
      final asset = _pendientes[i];
      if (_imagenesCache.containsKey(asset.id)) continue;
      if (_pidiendo.contains(asset.id)) continue;
      _pidiendo.add(asset.id);
      asset
          .thumbnailDataWithSize(const ThumbnailSize(800, 800))
          .then((datos) {
        _pidiendo.remove(asset.id);
        if (datos == null || !mounted) return;
        _imagenesCache[asset.id] = datos;
        setState(() {});
      });
    }

    final vigentes = <String>{};
    for (var i = _indiceActual; i < hasta; i++) {
      vigentes.add(_pendientes[i].id);
    }
    _imagenesCache.removeWhere((id, _) => !vigentes.contains(id));
  }

  // ----------------- VOZ -----------------

  Future<void> _alternarVoz() async {
    if (_vozActiva) {
      _detenerVoz();
      return;
    }
    final ok = await _speech.initialize(
      onStatus: _onEstadoVoz,
      onError: (e) {
        // reintenta en silencio; si falla seguido, el usuario puede apagar
      },
    );
    if (!ok) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'No se pudo activar el micrófono. Revisá el permiso y tu conexión.'),
          ),
        );
      }
      return;
    }
    if (_localeId == null) {
      try {
        final locales = await _speech.locales();
        for (final l in locales) {
          if (l.localeId.toLowerCase().startsWith('es')) {
            _localeId = l.localeId;
            break;
          }
        }
      } catch (_) {}
    }
    setState(() => _vozActiva = true);
    _empezarEscucha();
  }

  void _detenerVoz() {
    _vozActiva = false;
    _speech.stop();
    if (mounted) setState(() {});
  }

  Future<void> _empezarEscucha() async {
    if (!_vozActiva || !mounted) return;
    if (_speech.isListening) return;
    _ultimoProcesado = '';
    try {
      await _speech.listen(
        onResult: _onResultadoVoz,
        localeId: _localeId,
        listenFor: const Duration(minutes: 5),
        pauseFor: const Duration(seconds: 8),
        listenOptions: SpeechListenOptions(
          partialResults: true,
          cancelOnError: true,
          listenMode: ListenMode.dictation,
        ),
      );
    } catch (_) {
      // si falla el arranque, reintenta en un momento
      if (_vozActiva) {
        Future.delayed(const Duration(milliseconds: 500), _empezarEscucha);
      }
    }
  }

  void _onEstadoVoz(String estado) {
    // Cuando la sesión termina sola, la reanudamos (no frenamos por comando).
    if ((estado == 'done' || estado == 'notListening') && _vozActiva) {
      Future.delayed(const Duration(milliseconds: 200), _empezarEscucha);
    }
  }

  void _onResultadoVoz(SpeechRecognitionResult r) {
    if (!_vozActiva) return;
    final texto = r.recognizedWords.toLowerCase().trim();
    if (texto.isEmpty) return;

    // Solo miramos la parte NUEVA respecto a lo ya procesado en esta sesión,
    // así podemos encadenar comandos sin frenar el micrófono.
    String nuevo;
    if (_ultimoProcesado.isNotEmpty && texto.startsWith(_ultimoProcesado)) {
      nuevo = texto.substring(_ultimoProcesado.length);
    } else {
      nuevo = texto;
    }

    final accion = _interpretar(nuevo);
    if (accion == null) {
      if (r.finalResult) _ultimoProcesado = '';
      return;
    }

    // Anti-doble: ignora el mismo comando repetido en menos de 1 segundo.
    final ahora = DateTime.now();
    if (_ultimaAccion == accion &&
        ahora.difference(_ultimaHora).inMilliseconds < 1000) {
      return;
    }
    _ultimaAccion = accion;
    _ultimaHora = ahora;
    _ultimoProcesado = texto;
    _aplicarAccion(accion);
  }

  Accion? _interpretar(String texto) {
    final t = texto.toLowerCase().trim();
    if (t.isEmpty) return null;
    final tokens = t
        .split(RegExp(r'[^a-záéíóúñ]+'))
        .where((e) => e.isNotEmpty)
        .toList();
    bool frase(List<String> fs) => fs.any((f) => t.contains(f));
    bool palabra(List<String> ws) => ws.any((w) => tokens.contains(w));

    if (frase(['cortar', 'cortá', 'detener', 'pausa']) ||
        palabra(['parar', 'pará', 'para', 'stop', 'basta'])) {
      return Accion.cortar;
    }
    if (frase(['ampliar', 'ampli', 'aument', 'zoom', 'amplific',
          'completa', 'agrandar', 'pantalla completa']) ||
        palabra(['grande', 'ver'])) {
      return Accion.ampliar;
    }
    if (frase(['favorito', 'favorita', 'destac', 'estrella'])) {
      return Accion.favorito;
    }
    if (frase(['guardar', 'guardá', 'guarda', 'uardar', 'conservar',
          'mantener', 'manten', 'quedar', 'quedate']) ||
        palabra(['sí', 'si', 'dale'])) {
      return Accion.guardar;
    }
    if (frase(['eliminar', 'elimina', 'eliminá', 'borrar', 'borra', 'borrá',
          'quitar', 'quita', 'sacar', 'saca']) ||
        palabra(['no', 'basura'])) {
      return Accion.eliminar;
    }
    return null;
  }

  void _aplicarAccion(Accion a) {
    if (a == Accion.cortar) {
      _detenerVoz();
      return;
    }
    // Comandos de revisión: solo en la pila con pendientes
    if (_seccion != Seccion.revisar || _pendientes.isEmpty) return;
    switch (a) {
      case Accion.guardar:
        _controlador.swipe(CardSwiperDirection.right);
        break;
      case Accion.eliminar:
        _controlador.swipe(CardSwiperDirection.left);
        break;
      case Accion.favorito:
        _controlador.swipe(CardSwiperDirection.top);
        break;
      case Accion.ampliar:
        if (_indiceActual < _pendientes.length) {
          _abrirPantallaCompleta(_pendientes[_indiceActual]);
        }
        break;
      case Accion.cortar:
        break;
    }
  }

  // ----------------------------------------

  Set<String> _idsDe(Seccion s, Medio m) {
    if (s == Seccion.paraBorrar) return _borrar[m]!;
    if (s == Seccion.guardadas) return _guardadas[m]!;
    return _favoritos[m]!;
  }

  List<AssetEntity> _listaDe(Seccion s, Medio m) {
    final ids = _idsDe(s, m);
    return _todas
        .where((a) => _esDelMedio(a, m) && ids.contains(a.id))
        .toList();
  }

  bool _alDeslizar(int anterior, int? actual, CardSwiperDirection dir) {
    final asset = _pendientes[anterior];
    setState(() {
      _indiceActual = actual ?? anterior + 1;
      if (dir == CardSwiperDirection.left) {
        _borrar[_medio]!.add(asset.id);
      } else if (dir == CardSwiperDirection.right) {
        _guardadas[_medio]!.add(asset.id);
      } else if (dir == CardSwiperDirection.top) {
        _favoritos[_medio]!.add(asset.id);
      }
    });
    _guardarEstado();
    _precargar();
    return true;
  }

  Future<void> _abrirPantallaCompleta(AssetEntity asset) async {
    final reanudar = _vozActiva;
    if (reanudar) await _speech.stop();
    final decision = await Navigator.of(context).push<CardSwiperDirection>(
      MaterialPageRoute(
        builder: (_) => VisorPantallaCompleta(asset: asset),
      ),
    );
    if (decision != null && mounted) {
      _controlador.swipe(decision);
    }
    if (reanudar && _vozActiva && mounted) {
      _empezarEscucha();
    }
  }

  Future<void> _quitarDeLista(AssetEntity asset, Seccion s, Medio m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Deshacer'),
        content: const Text(
          'Este archivo va a volver a la pila de pendientes '
          'para que lo revises de nuevo.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Deshacer'),
          ),
        ],
      ),
    );

    if (ok != true) return;

    setState(() {
      _borrar[m]!.remove(asset.id);
      _guardadas[m]!.remove(asset.id);
      _favoritos[m]!.remove(asset.id);
    });
    await _guardarEstado();
    _recalcular();
  }

  Future<void> _borrarMarcadas(Medio m) async {
    final idsValidos = _todas
        .where((a) => _esDelMedio(a, m) && _borrar[m]!.contains(a.id))
        .map((a) => a.id)
        .toList();

    if (idsValidos.isEmpty) {
      _borrar[m]!.clear();
      await _guardarEstado();
      if (mounted) setState(() {});
      return;
    }

    final tipo = m == Medio.video ? 'video(s)' : 'imagen(es)';
    final totalTandas = (idsValidos.length / _lote).ceil();

    final confirmar = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Borrar archivos'),
        content: Text(
          'Vas a borrar ${idsValidos.length} $tipo de tu teléfono.\n\n'
          '${totalTandas > 1 ? 'Por ser muchos, se hace en $totalTandas tandas: '
              'Android te va a pedir confirmar una vez por tanda.\n\n' : ''}'
          'Android te va a pedir una confirmación final.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Continuar'),
          ),
        ],
      ),
    );

    if (confirmar != true) return;

    setState(() {
      _ocupado = true;
      _progresoBorrado = 'Preparando…';
    });

    final List<String> borradosTotal = [];
    bool cortado = false;

    for (var i = 0; i < idsValidos.length; i += _lote) {
      final fin = (i + _lote) > idsValidos.length ? idsValidos.length : i + _lote;
      final chunk = idsValidos.sublist(i, fin);

      if (mounted) {
        setState(() {
          _progresoBorrado = 'Borrando $fin de ${idsValidos.length}…';
        });
      }

      List<String> res;
      try {
        res = await PhotoManager.editor.deleteWithIds(chunk).timeout(
          const Duration(seconds: 300),
          onTimeout: () => <String>[],
        );
      } catch (_) {
        res = <String>[];
      }

      borradosTotal.addAll(res);

      if (res.isEmpty) {
        cortado = true;
        break;
      }
    }

    _borrar[m]!.removeAll(borradosTotal);
    await _guardarEstado();

    if (!mounted) return;
    setState(() {
      _ocupado = false;
      _progresoBorrado = null;
    });

    final mensaje = borradosTotal.isEmpty
        ? 'No se borró ningún archivo.'
        : 'Se borraron ${borradosTotal.length} archivo(s).'
            '${cortado && borradosTotal.isNotEmpty ? ' Se detuvo antes de terminar; podés volver a tocar Borrar para seguir.' : ''}';

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(mensaje)),
    );

    await _cargarTodo();
  }

  String get _titulo {
    final tipo = _medio == Medio.video ? 'Videos' : 'Imágenes';
    switch (_seccion) {
      case Seccion.revisar:
        return '$tipo · Revisar';
      case Seccion.paraBorrar:
        return '$tipo · Para borrar';
      case Seccion.guardadas:
        return '$tipo · Guardadas';
      case Seccion.favoritos:
        return '$tipo · Favoritos';
    }
  }

  int _pendientesDe(Medio m) {
    final decididos = <String>{}
      ..addAll(_borrar[m]!)
      ..addAll(_guardadas[m]!)
      ..addAll(_favoritos[m]!);
    return _todas
        .where((a) => _esDelMedio(a, m) && !decididos.contains(a.id))
        .length;
  }

  @override
  Widget build(BuildContext context) {
    if (_mostrarTutorial) {
      return TutorialSlider(
        onTerminar: () async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool('slider_tutorial_visto', true);
          if (mounted) setState(() => _mostrarTutorial = false);
        },
      );
    }

    final enRevisar = _seccion == Seccion.revisar;

    return Scaffold(
      appBar: AppBar(
        title: Text(_titulo),
        backgroundColor: Colors.transparent,
        actions: [
          if (enRevisar)
            IconButton(
              tooltip: _vozActiva ? 'Detener voz' : 'Activar voz',
              onPressed: _alternarVoz,
              icon: Icon(
                _vozActiva ? Icons.mic : Icons.mic_none,
                color: _vozActiva ? Colors.amber : Colors.white,
              ),
            ),
        ],
      ),
      drawer: _menu(),
      body: SafeArea(child: _cuerpo()),
    );
  }

  Widget _menu() {
    return Drawer(
      backgroundColor: const Color(0xFF1B1F2A),
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          const DrawerHeader(
            decoration: BoxDecoration(color: Color(0xFF232838)),
            child: Align(
              alignment: Alignment.bottomLeft,
              child: Text(
                'Slider',
                style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
              ),
            ),
          ),
          _encabezado('IMÁGENES'),
          ..._itemsDe(Medio.imagen),
          const Divider(color: Colors.white24),
          _encabezado('VIDEOS'),
          ..._itemsDe(Medio.video),
          const Divider(color: Colors.white24),
          ListTile(
            leading: const Icon(Icons.help_outline, color: Colors.white70),
            title: const Text('Cómo usar Slider',
                style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              setState(() => _mostrarTutorial = true);
            },
          ),
          const SizedBox(height: 20),
        ],
      ),
    );
  }

  Widget _encabezado(String texto) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        texto,
        style: const TextStyle(
          color: Colors.white38,
          fontSize: 12,
          fontWeight: FontWeight.bold,
          letterSpacing: 1.5,
        ),
      ),
    );
  }

  List<Widget> _itemsDe(Medio m) {
    return [
      _item(Icons.style, 'Revisar', _pendientesDe(m), m, Seccion.revisar),
      _item(Icons.delete_outline, 'Para borrar', _borrar[m]!.length, m,
          Seccion.paraBorrar),
      _item(Icons.check_circle_outline, 'Guardadas', _guardadas[m]!.length,
          m, Seccion.guardadas),
      _item(Icons.star_outline, 'Favoritos', _favoritos[m]!.length, m,
          Seccion.favoritos),
    ];
  }

  Widget _item(
      IconData icono, String texto, int cantidad, Medio m, Seccion s) {
    final activo = _medio == m && _seccion == s;
    return ListTile(
      dense: true,
      leading: Icon(icono,
          size: 22, color: activo ? Colors.amber : Colors.white70),
      title: Text(
        texto,
        style: TextStyle(color: activo ? Colors.amber : Colors.white),
      ),
      trailing:
          Text('$cantidad', style: const TextStyle(color: Colors.white54)),
      onTap: () {
        final cambioMedio = _medio != m;
        // Si salimos de la pantalla de revisión, apagamos la voz
        if (s != Seccion.revisar && _vozActiva) {
          _detenerVoz();
        }
        setState(() {
          _medio = m;
          _seccion = s;
        });
        Navigator.pop(context);
        if (cambioMedio) _recalcular();
      },
    );
  }

  Widget _cuerpo() {
    if (_cargando || _ocupado) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            if (_progresoBorrado != null) ...[
              const SizedBox(height: 16),
              Text(
                _progresoBorrado!,
                style: const TextStyle(color: Colors.white70),
              ),
            ],
          ],
        ),
      );
    }
    if (_sinPermiso) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Slider necesita permiso para ver tus fotos y videos.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: () => PhotoManager.openSetting(),
                child: const Text('Abrir ajustes'),
              ),
            ],
          ),
        ),
      );
    }

    if (_seccion == Seccion.revisar) return _vistaRevisar();
    return _vistaLista(_seccion, _medio);
  }

  Widget _vistaRevisar() {
    if (_pendientes.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.check_circle_outline,
                  color: Colors.greenAccent, size: 64),
              const SizedBox(height: 16),
              Text(
                _medio == Medio.video
                    ? 'No hay videos pendientes'
                    : 'No hay imágenes pendientes',
                style: const TextStyle(fontSize: 20),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              const Text(
                'Abrí el menú ☰ para ver tus listas.',
                style: TextStyle(color: Colors.white54),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Text(
            '${_pendientes.length} pendientes  ·  Tocá para ver en grande',
            style: const TextStyle(color: Colors.white70),
          ),
        ),
        if (_vozActiva)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.amber.withOpacity(0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.amber, width: 1),
            ),
            child: const Row(
              children: [
                Icon(Icons.mic, color: Colors.amber, size: 18),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Escuchando… "guardar", "eliminar", "favorito", "ampliar", "cortar"',
                    style: TextStyle(color: Colors.amber, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: CardSwiper(
            controller: _controlador,
            cardsCount: _pendientes.length,
            numberOfCardsDisplayed:
                _pendientes.length >= 3 ? 3 : _pendientes.length,
            isLoop: false,
            backCardOffset: const Offset(0, 32),
            padding: const EdgeInsets.all(20),
            allowedSwipeDirection: const AllowedSwipeDirection.only(
              left: true,
              right: true,
              up: true,
            ),
            onSwipe: _alDeslizar,
            cardBuilder: (context, index, dx, dy) => _tarjeta(index, dx, dy),
          ),
        ),
        _panelInferior(),
      ],
    );
  }

  Widget _vistaLista(Seccion s, Medio m) {
    final lista = _listaDe(s, m);

    if (lista.isEmpty) {
      return const Center(
        child: Text('Esta lista está vacía.',
            style: TextStyle(color: Colors.white54)),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(
            '${lista.length} archivo(s)  ·  Tocá uno para deshacer',
            style: const TextStyle(color: Colors.white70),
          ),
        ),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 6,
              crossAxisSpacing: 6,
            ),
            itemCount: lista.length,
            itemBuilder: (context, i) {
              final asset = lista[i];
              return GestureDetector(
                onTap: () => _quitarDeLista(asset, s, m),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Container(color: const Color(0xFF1B1F2A)),
                      FutureBuilder<Uint8List?>(
                        future: asset.thumbnailDataWithSize(
                            const ThumbnailSize(300, 300)),
                        builder: (context, snap) {
                          if (snap.data == null) return const SizedBox();
                          return Image.memory(snap.data!, fit: BoxFit.cover);
                        },
                      ),
                      if (asset.type == AssetType.video)
                        const Positioned(
                          bottom: 4,
                          right: 4,
                          child: Icon(Icons.play_circle_fill,
                              color: Colors.white, size: 20),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        if (s == Seccion.paraBorrar)
          Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () => _borrarMarcadas(m),
                icon: const Icon(Icons.delete_forever),
                label: Text('Borrar ${lista.length} archivo(s)'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.redAccent,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _tarjeta(int index, int dx, int dy) {
    final asset = _pendientes[index];
    final esVideo = asset.type == AssetType.video;
    final esActual = index == _indiceActual;
    final datos = _imagenesCache[asset.id];

    final contenido = ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(color: const Color(0xFF1B1F2A)),
          if (datos != null)
            Image.memory(datos, fit: BoxFit.cover, gaplessPlayback: true)
          else
            const Center(child: CircularProgressIndicator()),
          if (esVideo && esActual)
            TarjetaVideo(
              key: ValueKey(asset.id),
              asset: asset,
              miniatura: datos,
            ),
          if (esVideo)
            Positioned(
              top: 16,
              right: 16,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.videocam, color: Colors.white, size: 16),
                    const SizedBox(width: 6),
                    Text(
                      _duracion(asset.duration),
                      style:
                          const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
          if (dx < -10)
            _etiqueta('BORRAR', Colors.redAccent, Alignment.topRight),
          if (dx > 10)
            _etiqueta('GUARDAR', Colors.greenAccent, Alignment.topLeft),
          if (dy < -10)
            _etiqueta('FAVORITO', Colors.amber, Alignment.bottomCenter),
        ],
      ),
    );

    if (esActual) {
      return GestureDetector(
        onTap: () => _abrirPantallaCompleta(asset),
        child: contenido,
      );
    }
    return contenido;
  }

  String _duracion(int segundos) {
    final m = segundos ~/ 60;
    final s = segundos % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  Widget _etiqueta(String texto, Color color, Alignment alineacion) {
    return Align(
      alignment: alineacion,
      child: Container(
        margin: const EdgeInsets.all(24),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          border: Border.all(color: color, width: 3),
          borderRadius: BorderRadius.circular(10),
          color: Colors.black54,
        ),
        child: Text(
          texto,
          style: TextStyle(
            color: color,
            fontSize: 24,
            fontWeight: FontWeight.bold,
            letterSpacing: 2,
          ),
        ),
      ),
    );
  }

  Widget _panelInferior() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _boton(Icons.delete_outline, Colors.redAccent,
                  () => _controlador.swipe(CardSwiperDirection.left)),
              _boton(Icons.star_outline, Colors.amber,
                  () => _controlador.swipe(CardSwiperDirection.top)),
              _boton(Icons.check, Colors.greenAccent,
                  () => _controlador.swipe(CardSwiperDirection.right)),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            'Para borrar: ${_borrar[_medio]!.length}   ·   '
            'Guardadas: ${_guardadas[_medio]!.length}   ·   '
            'Favoritos: ${_favoritos[_medio]!.length}',
            style: const TextStyle(fontSize: 13, color: Colors.white54),
          ),
        ],
      ),
    );
  }

  Widget _boton(IconData icono, Color color, VoidCallback alTocar) {
    return GestureDetector(
      onTap: alTocar,
      child: Container(
        width: 62,
        height: 62,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0xFF1B1F2A),
          border: Border.all(color: color, width: 2),
        ),
        child: Icon(icono, color: color, size: 30),
      ),
    );
  }
}

class TarjetaVideo extends StatefulWidget {
  final AssetEntity asset;
  final Uint8List? miniatura;

  const TarjetaVideo({
    super.key,
    required this.asset,
    this.miniatura,
  });

  @override
  State<TarjetaVideo> createState() => _TarjetaVideoState();
}

class _TarjetaVideoState extends State<TarjetaVideo> {
  VideoPlayerController? _ctrl;
  bool _listo = false;
  bool _fallo = false;
  bool _cancelado = false;

  @override
  void initState() {
    super.initState();
    _preparar();
  }

  Future<void> _preparar() async {
    await Future.delayed(const Duration(milliseconds: 500));
    if (_cancelado || !mounted) return;

    VideoPlayerController? ctrl;
    try {
      final File? archivo = await widget.asset.file;
      if (_cancelado || !mounted || archivo == null) {
        _marcarFallo();
        return;
      }

      ctrl = VideoPlayerController.file(archivo);
      await ctrl.initialize();

      if (_cancelado || !mounted) {
        await ctrl.dispose();
        return;
      }

      await ctrl.setVolume(0);
      await ctrl.setLooping(true);
      await ctrl.play();

      if (_cancelado || !mounted) {
        await ctrl.dispose();
        return;
      }

      setState(() {
        _ctrl = ctrl;
        _listo = true;
      });
    } catch (_) {
      await ctrl?.dispose();
      _marcarFallo();
    }
  }

  void _marcarFallo() {
    if (_cancelado || !mounted) return;
    setState(() => _fallo = true);
  }

  @override
  void dispose() {
    _cancelado = true;
    _ctrl?.dispose();
    _ctrl = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_listo && _ctrl != null) {
      return FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: _ctrl!.value.size.width,
          height: _ctrl!.value.size.height,
          child: VideoPlayer(_ctrl!),
        ),
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        if (widget.miniatura != null)
          Image.memory(widget.miniatura!, fit: BoxFit.cover)
        else
          Container(color: const Color(0xFF1B1F2A)),
        if (!_fallo) const Center(child: CircularProgressIndicator()),
      ],
    );
  }
}

// ----------------- Tutorial de inicio -----------------

class TutorialSlider extends StatefulWidget {
  final VoidCallback onTerminar;
  const TutorialSlider({super.key, required this.onTerminar});

  @override
  State<TutorialSlider> createState() => _TutorialSliderState();
}

class _TutorialSliderState extends State<TutorialSlider> {
  final PageController _pc = PageController();
  int _pagina = 0;

  final List<_Slide> _slides = const [
    _Slide(
      icono: Icons.swipe,
      titulo: '¡Bienvenido a Slider!',
      texto:
          'Revisá tu galería deslizando: una foto o video por vez, y decidís rápido qué hacer con cada uno.',
    ),
    _Slide(
      icono: Icons.gesture,
      titulo: 'Deslizá para decidir',
      texto:
          'Izquierda = eliminar.  Derecha = guardar.  Arriba = favorito.\n\nTambién podés usar los tres botones de abajo.',
    ),
    _Slide(
      icono: Icons.zoom_in,
      titulo: 'Mirá en grande',
      texto:
          'Tocá la foto o el video para verlo a pantalla completa. Con el menú ☰ entrás a tus listas: Imágenes y Videos, Para borrar, Guardadas y Favoritos.',
    ),
    _Slide(
      icono: Icons.mic,
      titulo: 'Controlalo con la voz',
      texto:
          'Tocá el micrófono y decí: "guardar", "eliminar", "favorito" o "ampliar". Decí "cortar" para apagar la voz.\n\n(Necesita permiso de micrófono y, en muchos equipos, internet.)',
    ),
  ];

  @override
  void dispose() {
    _pc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ultima = _pagina == _slides.length - 1;
    return Scaffold(
      backgroundColor: const Color(0xFF11131A),
      body: SafeArea(
        child: Column(
          children: [
            Align(
              alignment: Alignment.topRight,
              child: TextButton(
                onPressed: widget.onTerminar,
                child: const Text('Saltar',
                    style: TextStyle(color: Colors.white54)),
              ),
            ),
            Expanded(
              child: PageView.builder(
                controller: _pc,
                itemCount: _slides.length,
                onPageChanged: (i) => setState(() => _pagina = i),
                itemBuilder: (context, i) {
                  final s = _slides[i];
                  return Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(s.icono, size: 96, color: Colors.amber),
                        const SizedBox(height: 32),
                        Text(
                          s.titulo,
                          style: const TextStyle(
                              fontSize: 24, fontWeight: FontWeight.bold),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 20),
                        Text(
                          s.texto,
                          style: const TextStyle(
                              fontSize: 16, color: Colors.white70, height: 1.4),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(
                _slides.length,
                (i) => Container(
                  margin: const EdgeInsets.all(4),
                  width: i == _pagina ? 22 : 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: i == _pagina ? Colors.amber : Colors.white24,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(24),
              child: SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: () {
                    if (ultima) {
                      widget.onTerminar();
                    } else {
                      _pc.nextPage(
                        duration: const Duration(milliseconds: 300),
                        curve: Curves.easeOut,
                      );
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.amber,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  child: Text(ultima ? 'Empezar' : 'Siguiente'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Slide {
  final IconData icono;
  final String titulo;
  final String texto;
  const _Slide({
    required this.icono,
    required this.titulo,
    required this.texto,
  });
}

// ----------------- Visor a pantalla completa -----------------

class VisorPantallaCompleta extends StatelessWidget {
  final AssetEntity asset;

  const VisorPantallaCompleta({super.key, required this.asset});

  @override
  Widget build(BuildContext context) {
    final esVideo = asset.type == AssetType.video;

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: esVideo
                  ? VisorVideo(asset: asset)
                  : VisorImagen(asset: asset),
            ),
            Positioned(
              top: 8,
              left: 8,
              child: _circulo(
                icono: Icons.close,
                color: Colors.white,
                onTap: () => Navigator.pop(context),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 24,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _botonDecision(Icons.delete_outline, Colors.redAccent,
                      () => Navigator.pop(context, CardSwiperDirection.left)),
                  _botonDecision(Icons.star_outline, Colors.amber,
                      () => Navigator.pop(context, CardSwiperDirection.top)),
                  _botonDecision(Icons.check, Colors.greenAccent,
                      () => Navigator.pop(context, CardSwiperDirection.right)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _circulo({
    required IconData icono,
    required Color color,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 44,
        height: 44,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black54,
        ),
        child: Icon(icono, color: color, size: 26),
      ),
    );
  }

  Widget _botonDecision(IconData icono, Color color, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 62,
        height: 62,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black.withOpacity(0.55),
          border: Border.all(color: color, width: 2),
        ),
        child: Icon(icono, color: color, size: 30),
      ),
    );
  }
}

class VisorImagen extends StatelessWidget {
  final AssetEntity asset;

  const VisorImagen({super.key, required this.asset});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<File?>(
      future: asset.file,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snap.data == null) {
          return const Center(
            child: Text('No se pudo abrir la imagen.',
                style: TextStyle(color: Colors.white70)),
          );
        }
        return InteractiveViewer(
          minScale: 1.0,
          maxScale: 5.0,
          child: Center(
            child: Image.file(snap.data!, fit: BoxFit.contain),
          ),
        );
      },
    );
  }
}

class VisorVideo extends StatefulWidget {
  final AssetEntity asset;

  const VisorVideo({super.key, required this.asset});

  @override
  State<VisorVideo> createState() => _VisorVideoState();
}

class _VisorVideoState extends State<VisorVideo> {
  VideoPlayerController? _ctrl;
  bool _listo = false;
  bool _fallo = false;

  @override
  void initState() {
    super.initState();
    _preparar();
  }

  Future<void> _preparar() async {
    try {
      final File? archivo = await widget.asset.file;
      if (!mounted || archivo == null) {
        setState(() => _fallo = true);
        return;
      }
      final ctrl = VideoPlayerController.file(archivo);
      await ctrl.initialize();
      if (!mounted) {
        await ctrl.dispose();
        return;
      }
      await ctrl.setVolume(1.0);
      await ctrl.setLooping(false);
      await ctrl.play();
      setState(() {
        _ctrl = ctrl;
        _listo = true;
      });
      ctrl.addListener(() {
        if (mounted) setState(() {});
      });
    } catch (_) {
      if (mounted) setState(() => _fallo = true);
    }
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  void _playPause() {
    final c = _ctrl;
    if (c == null) return;
    setState(() {
      if (c.value.isPlaying) {
        c.pause();
      } else {
        c.play();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_fallo) {
      return const Center(
        child: Text('No se pudo reproducir el video.',
            style: TextStyle(color: Colors.white70)),
      );
    }
    if (!_listo || _ctrl == null) {
      return const Center(child: CircularProgressIndicator());
    }

    final c = _ctrl!;
    return Stack(
      children: [
        Center(
          child: AspectRatio(
            aspectRatio: c.value.aspectRatio,
            child: GestureDetector(
              onTap: _playPause,
              child: VideoPlayer(c),
            ),
          ),
        ),
        Center(
          child: GestureDetector(
            onTap: _playPause,
            child: Container(
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.black38,
              ),
              padding: const EdgeInsets.all(12),
              child: Icon(
                c.value.isPlaying ? Icons.pause : Icons.play_arrow,
                color: Colors.white,
                size: 48,
              ),
            ),
          ),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 100,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              VideoProgressIndicator(
                c,
                allowScrubbing: true,
                colors: const VideoProgressColors(
                  playedColor: Colors.amber,
                  bufferedColor: Colors.white24,
                  backgroundColor: Colors.white12,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(_fmt(c.value.position),
                      style: const TextStyle(
                          color: Colors.white70, fontSize: 12)),
                  Text(_fmt(c.value.duration),
                      style: const TextStyle(
                          color: Colors.white70, fontSize: 12)),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
