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
  bool _comandoEnCurso = false;
  String? _localeId;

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
      onError: (e) {},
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
    try {
      await _speech.listen(
        onResult: _onResultadoVoz,
        localeId: _localeId,
        listenFor: const Duration(seconds: 30),
        pauseFor: const Duration(seconds: 4),
        listenOptions: SpeechListenOptions(
          partialResults: true,
          cancelOnError: true,
          listenMode: ListenMode.dictation,
        ),
      );
    } catch (_) {
      if (_vozActiva) {
        Future.delayed(const Duration(milliseconds: 600), _empezarEscucha);
      }
    }
  }

  void _onEstadoVoz(String estado) {
    if ((estado == 'done' || estado == 'notListening') &&
        _vozActiva &&
        !_comandoEnCurso) {
      Future.delayed(const Duration(milliseconds: 300), _empezarEscucha);
    }
  }

  void _onResultadoVoz(SpeechRecognitionResult r) {
    if (_comandoEnCurso || !_vozActiva) return;
    final accion = _interpretar(r.recognizedWords);
    if (accion == null) return;
    _comandoEnCurso = true;
    _speech.stop();
    _aplicarAccion(accion);
    _comandoEnCurso = false;
    if (_vozActiva && accion != Accion.cortar) {
      Future.delayed(const Duration(milliseconds: 500), _empezarEscucha);
    }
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
    if (frase(['guardar', 'guarda', 'guardá', 'conservar']) ||
        palabra(['sí', 'si', 'dale'])) {
      return Accion.guardar;
    }
    if (frase(['eliminar', 'elimina', 'eliminá', 'borrar', 'borra', 'borrá']) ||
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
