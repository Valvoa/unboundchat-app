// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/spacing.dart';
import '../../domain/conversation_icon_choice.dart';

/// Hue palette for the AI-picked conversation tiles.
///
/// Each token resolves to the Open Rail topic hue in [AppTileHue]. Topic
/// colours stay stable across light and dark themes.
enum HueToken {
  navy,
  teal,
  amber,
  rose,
  violet,
  green,
  cyan;

  /// Resolve a hue token by its name (`navy`, `teal`, …). Falls back to
  /// `navy` when the input is null or unrecognised.
  static HueToken parse(String? name) {
    if (name == null) return HueToken.navy;
    final lower = name.trim().toLowerCase();
    for (final h in HueToken.values) {
      if (h.name == lower) return h;
    }
    return HueToken.navy;
  }
}

/// Resolved render colors for a [HueToken] tile.
@immutable
class HueColors {
  final Color background;
  final Color foreground;
  final Color border;

  const HueColors({
    required this.background,
    required this.foreground,
    required this.border,
  });
}

/// Topic colors are stable across themes and accent picks.
final Map<HueToken, HueColors> _hueColorsCache = {};

HueColors hueColorsFor(HueToken token) =>
    _hueColorsCache.putIfAbsent(token, () {
      final colors = AppTileHue.resolve(
        AppTileHue.hueTokenHues[token.name] ?? AppTileHue.hueTokenHues['navy']!,
      );
      return HueColors(
        background: colors.bg,
        foreground: colors.fg,
        border: colors.border,
      );
    });

/// Curated subset of Phosphor duotone icons available to the picker. The
/// AI prompt enumerates these names; anything outside falls back to
/// `chats`. Keep names lowercase-kebab — that's what the LLM emits and
/// what we match here.
const Map<String, PhosphorDuotoneIconData> _phosphorDuotoneRegistry = {
  // Default
  'chats': PhosphorIconsDuotone.chats,
  'chats-circle': PhosphorIconsDuotone.chatsCircle,
  // Work / business
  'briefcase': PhosphorIconsDuotone.briefcase,
  'building': PhosphorIconsDuotone.building,
  'invoice': PhosphorIconsDuotone.invoice,
  'receipt': PhosphorIconsDuotone.receipt,
  // Personal / lifestyle
  'house': PhosphorIconsDuotone.house,
  'heart': PhosphorIconsDuotone.heart,
  'person': PhosphorIconsDuotone.person,
  'users': PhosphorIconsDuotone.users,
  'handshake': PhosphorIconsDuotone.handshake,
  'smiley-wink': PhosphorIconsDuotone.smileyWink,
  // Reading / writing
  'book-open': PhosphorIconsDuotone.bookOpen,
  'books': PhosphorIconsDuotone.books,
  'newspaper': PhosphorIconsDuotone.newspaper,
  'note': PhosphorIconsDuotone.note,
  'notebook': PhosphorIconsDuotone.notebook,
  'pen-nib': PhosphorIconsDuotone.penNib,
  'pencil-simple': PhosphorIconsDuotone.pencilSimple,
  'file-text': PhosphorIconsDuotone.fileText,
  // Creative / ideas
  'paint-brush': PhosphorIconsDuotone.paintBrush,
  'palette': PhosphorIconsDuotone.palette,
  'sparkle': PhosphorIconsDuotone.sparkle,
  'lightbulb': PhosphorIconsDuotone.lightbulb,
  'magic-wand': PhosphorIconsDuotone.magicWand,
  // Research / experiments
  'magnifying-glass': PhosphorIconsDuotone.magnifyingGlass,
  'flask': PhosphorIconsDuotone.flask,
  'microscope': PhosphorIconsDuotone.microscope,
  'test-tube': PhosphorIconsDuotone.testTube,
  // Growth / nature
  'chart-line-up': PhosphorIconsDuotone.chartLineUp,
  'tree': PhosphorIconsDuotone.tree,
  'plant': PhosphorIconsDuotone.plant,
  'leaf': PhosphorIconsDuotone.leaf,
  // Analytics / data
  'chart-bar': PhosphorIconsDuotone.chartBar,
  'chart-pie-slice': PhosphorIconsDuotone.chartPieSlice,
  'database': PhosphorIconsDuotone.database,
  // Finance
  'currency-dollar': PhosphorIconsDuotone.currencyDollar,
  'wallet': PhosphorIconsDuotone.wallet,
  'credit-card': PhosphorIconsDuotone.creditCard,
  'bank': PhosphorIconsDuotone.bank,
  // Code / engineering
  'code': PhosphorIconsDuotone.code,
  'terminal-window': PhosphorIconsDuotone.terminalWindow,
  'wrench': PhosphorIconsDuotone.wrench,
  'gear': PhosphorIconsDuotone.gear,
  'gear-six': PhosphorIconsDuotone.gearSix,
  'cpu': PhosphorIconsDuotone.cpu,
  // Privacy / security
  'lock': PhosphorIconsDuotone.lock,
  'shield-check': PhosphorIconsDuotone.shieldCheck,
  'key': PhosphorIconsDuotone.key,
  // Calendar / planning
  'calendar': PhosphorIconsDuotone.calendar,
  'list-checks': PhosphorIconsDuotone.listChecks,
  'clipboard-text': PhosphorIconsDuotone.clipboardText,
  // Health
  'heartbeat': PhosphorIconsDuotone.heartbeat,
  'pill': PhosphorIconsDuotone.pill,
  'stethoscope': PhosphorIconsDuotone.stethoscope,
  // Food / drink
  'fork-knife': PhosphorIconsDuotone.forkKnife,
  'coffee': PhosphorIconsDuotone.coffee,
  // Travel
  'airplane-tilt': PhosphorIconsDuotone.airplaneTilt,
  'map-pin': PhosphorIconsDuotone.mapPin,
  'suitcase': PhosphorIconsDuotone.suitcase,
  'compass': PhosphorIconsDuotone.compass,
  // Media
  'image': PhosphorIconsDuotone.image,
  'camera': PhosphorIconsDuotone.camera,
  'music-note': PhosphorIconsDuotone.musicNote,
  'video': PhosphorIconsDuotone.video,
  'microphone': PhosphorIconsDuotone.microphone,
  // Misc / objects
  'rocket': PhosphorIconsDuotone.rocket,
  'lightning': PhosphorIconsDuotone.lightning,
  'horse': PhosphorIconsDuotone.horse,
  'cheese': PhosphorIconsDuotone.cheese,
  'cloud': PhosphorIconsDuotone.cloud,
  'globe': PhosphorIconsDuotone.globe,
  'gift': PhosphorIconsDuotone.gift,
  'shopping-bag': PhosphorIconsDuotone.shoppingBag,
  'star': PhosphorIconsDuotone.star,
  'robot': PhosphorIconsDuotone.robot,
};

// Additional classifier topics are renderable but do not expand the shipped
// manual picker or the naming model's prompt.
const Map<String, PhosphorDuotoneIconData> _classifierDuotoneRegistry = {
  'briefcase-metal': PhosphorIconsDuotone.briefcaseMetal,
  'building-office': PhosphorIconsDuotone.buildingOffice,
  'buildings': PhosphorIconsDuotone.buildings,
  'presentation-chart': PhosphorIconsDuotone.presentationChart,
  'kanban': PhosphorIconsDuotone.kanban,
  'strategy': PhosphorIconsDuotone.strategy,
  'target': PhosphorIconsDuotone.target,
  'notepad': PhosphorIconsDuotone.notepad,
  'lectern': PhosphorIconsDuotone.lectern,
  'megaphone': PhosphorIconsDuotone.megaphone,
  'identification-badge': PhosphorIconsDuotone.identificationBadge,
  'office-chair': PhosphorIconsDuotone.officeChair,
  'desk': PhosphorIconsDuotone.desk,
  'stamp': PhosphorIconsDuotone.stamp,
  'archive': PhosphorIconsDuotone.archive,
  'folders': PhosphorIconsDuotone.folders,
  'user-list': PhosphorIconsDuotone.userList,
  'users-three': PhosphorIconsDuotone.usersThree,
  'video-conference': PhosphorIconsDuotone.videoConference,
  'printer': PhosphorIconsDuotone.printer,
  'envelope': PhosphorIconsDuotone.envelope,
  'mailbox': PhosphorIconsDuotone.mailbox,
  'phone-call': PhosphorIconsDuotone.phoneCall,
  'coins': PhosphorIconsDuotone.coins,
  'money': PhosphorIconsDuotone.money,
  'piggy-bank': PhosphorIconsDuotone.piggyBank,
  'currency-eur': PhosphorIconsDuotone.currencyEur,
  'currency-gbp': PhosphorIconsDuotone.currencyGbp,
  'currency-btc': PhosphorIconsDuotone.currencyBtc,
  'currency-eth': PhosphorIconsDuotone.currencyEth,
  'currency-rub': PhosphorIconsDuotone.currencyRub,
  'currency-jpy': PhosphorIconsDuotone.currencyJpy,
  'currency-inr': PhosphorIconsDuotone.currencyInr,
  'calculator': PhosphorIconsDuotone.calculator,
  'cash-register': PhosphorIconsDuotone.cashRegister,
  'hand-coins': PhosphorIconsDuotone.handCoins,
  'tip-jar': PhosphorIconsDuotone.tipJar,
  'vault': PhosphorIconsDuotone.vault,
  'percent': PhosphorIconsDuotone.percent,
  'contactless-payment': PhosphorIconsDuotone.contactlessPayment,
  'gavel': PhosphorIconsDuotone.gavel,
  'scales': PhosphorIconsDuotone.scales,
  'certificate': PhosphorIconsDuotone.certificate,
  'identification-card': PhosphorIconsDuotone.identificationCard,
  'fingerprint': PhosphorIconsDuotone.fingerprint,
  'lock-key': PhosphorIconsDuotone.lockKey,
  'password': PhosphorIconsDuotone.password,
  'police-car': PhosphorIconsDuotone.policeCar,
  'siren': PhosphorIconsDuotone.siren,
  'lifebuoy': PhosphorIconsDuotone.lifebuoy,
  'fire-extinguisher': PhosphorIconsDuotone.fireExtinguisher,
  'hard-hat': PhosphorIconsDuotone.hardHat,
  'circuitry': PhosphorIconsDuotone.circuitry,
  'laptop': PhosphorIconsDuotone.laptop,
  'desktop-tower': PhosphorIconsDuotone.desktopTower,
  'device-mobile': PhosphorIconsDuotone.deviceMobile,
  'git-branch': PhosphorIconsDuotone.gitBranch,
  'bug': PhosphorIconsDuotone.bug,
  'head-circuit': PhosphorIconsDuotone.headCircuit,
  'network': PhosphorIconsDuotone.network,
  'graphics-card': PhosphorIconsDuotone.graphicsCard,
  'qr-code': PhosphorIconsDuotone.qrCode,
  'binary': PhosphorIconsDuotone.binary,
  'function': PhosphorIconsDuotone.function,
  'usb': PhosphorIconsDuotone.usb,
  'plug': PhosphorIconsDuotone.plug,
  'three-d': PhosphorIconsDuotone.threeD,
  'virtual-reality': PhosphorIconsDuotone.virtualReality,
  'drone': PhosphorIconsDuotone.drone,
  'rocket-launch': PhosphorIconsDuotone.rocketLaunch,
  'atom': PhosphorIconsDuotone.atom,
  'dna': PhosphorIconsDuotone.dna,
  'planet': PhosphorIconsDuotone.planet,
  'globe-hemisphere-east': PhosphorIconsDuotone.globeHemisphereEast,
  'graduation-cap': PhosphorIconsDuotone.graduationCap,
  'student': PhosphorIconsDuotone.student,
  'chalkboard-teacher': PhosphorIconsDuotone.chalkboardTeacher,
  'book': PhosphorIconsDuotone.book,
  'exam': PhosphorIconsDuotone.exam,
  'pencil-ruler': PhosphorIconsDuotone.pencilRuler,
  'math-operations': PhosphorIconsDuotone.mathOperations,
  'pi': PhosphorIconsDuotone.pi,
  'sigma': PhosphorIconsDuotone.sigma,
  'binoculars': PhosphorIconsDuotone.binoculars,
  'magnet': PhosphorIconsDuotone.magnet,
  'thermometer': PhosphorIconsDuotone.thermometer,
  'translate': PhosphorIconsDuotone.translate,
  'brain': PhosphorIconsDuotone.brain,
  'first-aid-kit': PhosphorIconsDuotone.firstAidKit,
  'hospital': PhosphorIconsDuotone.hospital,
  'syringe': PhosphorIconsDuotone.syringe,
  'bandaids': PhosphorIconsDuotone.bandaids,
  'tooth': PhosphorIconsDuotone.tooth,
  'eyeglasses': PhosphorIconsDuotone.eyeglasses,
  'ear': PhosphorIconsDuotone.ear,
  'baby': PhosphorIconsDuotone.baby,
  'baby-carriage': PhosphorIconsDuotone.babyCarriage,
  'pulse': PhosphorIconsDuotone.pulse,
  'wheelchair': PhosphorIconsDuotone.wheelchair,
  'prescription': PhosphorIconsDuotone.prescription,
  'virus': PhosphorIconsDuotone.virus,
  'face-mask': PhosphorIconsDuotone.faceMask,
  'hand-heart': PhosphorIconsDuotone.handHeart,
  'drop': PhosphorIconsDuotone.drop,
  'bone': PhosphorIconsDuotone.bone,
  'ambulance': PhosphorIconsDuotone.ambulance,
  'bed': PhosphorIconsDuotone.bed,
  'coffee-bean': PhosphorIconsDuotone.coffeeBean,
  'tea-bag': PhosphorIconsDuotone.teaBag,
  'cooking-pot': PhosphorIconsDuotone.cookingPot,
  'chef-hat': PhosphorIconsDuotone.chefHat,
  'bowl-food': PhosphorIconsDuotone.bowlFood,
  'bowl-steam': PhosphorIconsDuotone.bowlSteam,
  'pizza': PhosphorIconsDuotone.pizza,
  'hamburger': PhosphorIconsDuotone.hamburger,
  'bread': PhosphorIconsDuotone.bread,
  'cake': PhosphorIconsDuotone.cake,
  'cookie': PhosphorIconsDuotone.cookie,
  'ice-cream': PhosphorIconsDuotone.iceCream,
  'popsicle': PhosphorIconsDuotone.popsicle,
  'egg': PhosphorIconsDuotone.egg,
  'carrot': PhosphorIconsDuotone.carrot,
  'avocado': PhosphorIconsDuotone.avocado,
  'pepper': PhosphorIconsDuotone.pepper,
  'orange': PhosphorIconsDuotone.orange,
  'cherries': PhosphorIconsDuotone.cherries,
  'shrimp': PhosphorIconsDuotone.shrimp,
  'onigiri': PhosphorIconsDuotone.onigiri,
  'wine': PhosphorIconsDuotone.wine,
  'beer-stein': PhosphorIconsDuotone.beerStein,
  'martini': PhosphorIconsDuotone.martini,
  'champagne': PhosphorIconsDuotone.champagne,
  'pint-glass': PhosphorIconsDuotone.pintGlass,
  'knife': PhosphorIconsDuotone.knife,
  'oven': PhosphorIconsDuotone.oven,
  'basket': PhosphorIconsDuotone.basket,
  'grains': PhosphorIconsDuotone.grains,
  'couch': PhosphorIconsDuotone.couch,
  'armchair': PhosphorIconsDuotone.armchair,
  'bathtub': PhosphorIconsDuotone.bathtub,
  'shower': PhosphorIconsDuotone.shower,
  'lamp': PhosphorIconsDuotone.lamp,
  'door': PhosphorIconsDuotone.door,
  'broom': PhosphorIconsDuotone.broom,
  'washing-machine': PhosphorIconsDuotone.washingMachine,
  'spray-bottle': PhosphorIconsDuotone.sprayBottle,
  'paint-roller': PhosphorIconsDuotone.paintRoller,
  'hammer': PhosphorIconsDuotone.hammer,
  'screwdriver': PhosphorIconsDuotone.screwdriver,
  'toolbox': PhosphorIconsDuotone.toolbox,
  'ladder': PhosphorIconsDuotone.ladder,
  'garage': PhosphorIconsDuotone.garage,
  'potted-plant': PhosphorIconsDuotone.pottedPlant,
  'dog': PhosphorIconsDuotone.dog,
  'cat': PhosphorIconsDuotone.cat,
  'paw-print': PhosphorIconsDuotone.pawPrint,
  'bird': PhosphorIconsDuotone.bird,
  'rabbit': PhosphorIconsDuotone.rabbit,
  'fish-simple': PhosphorIconsDuotone.fishSimple,
  'fan': PhosphorIconsDuotone.fan,
  'solar-panel': PhosphorIconsDuotone.solarPanel,
  'lockers': PhosphorIconsDuotone.lockers,
  'trash': PhosphorIconsDuotone.trash,
  'suitcase-rolling': PhosphorIconsDuotone.suitcaseRolling,
  'map-trifold': PhosphorIconsDuotone.mapTrifold,
  'ticket': PhosphorIconsDuotone.ticket,
  'building-apartment': PhosphorIconsDuotone.buildingApartment,
  'city': PhosphorIconsDuotone.city,
  'bridge': PhosphorIconsDuotone.bridge,
  'lighthouse': PhosphorIconsDuotone.lighthouse,
  'castle-turret': PhosphorIconsDuotone.castleTurret,
  'tent': PhosphorIconsDuotone.tent,
  'island': PhosphorIconsDuotone.island,
  'tree-palm': PhosphorIconsDuotone.treePalm,
  'beach-ball': PhosphorIconsDuotone.beachBall,
  'umbrella': PhosphorIconsDuotone.umbrella,
  'sun-horizon': PhosphorIconsDuotone.sunHorizon,
  'park': PhosphorIconsDuotone.park,
  'picnic-table': PhosphorIconsDuotone.picnicTable,
  'campfire': PhosphorIconsDuotone.campfire,
  'mountains': PhosphorIconsDuotone.mountains,
  'road-horizon': PhosphorIconsDuotone.roadHorizon,
  'car': PhosphorIconsDuotone.car,
  'jeep': PhosphorIconsDuotone.jeep,
  'van': PhosphorIconsDuotone.van,
  'truck': PhosphorIconsDuotone.truck,
  'bus': PhosphorIconsDuotone.bus,
  'taxi': PhosphorIconsDuotone.taxi,
  'train': PhosphorIconsDuotone.train,
  'tram': PhosphorIconsDuotone.tram,
  'subway': PhosphorIconsDuotone.subway,
  'boat': PhosphorIconsDuotone.boat,
  'sailboat': PhosphorIconsDuotone.sailboat,
  'anchor': PhosphorIconsDuotone.anchor,
  'bicycle': PhosphorIconsDuotone.bicycle,
  'motorcycle': PhosphorIconsDuotone.motorcycle,
  'scooter': PhosphorIconsDuotone.scooter,
  'tractor': PhosphorIconsDuotone.tractor,
  'engine': PhosphorIconsDuotone.engine,
  'steering-wheel': PhosphorIconsDuotone.steeringWheel,
  'gas-pump': PhosphorIconsDuotone.gasPump,
  'charging-station': PhosphorIconsDuotone.chargingStation,
  'tire': PhosphorIconsDuotone.tire,
  'traffic-cone': PhosphorIconsDuotone.trafficCone,
  'barbell': PhosphorIconsDuotone.barbell,
  'basketball': PhosphorIconsDuotone.basketball,
  'soccer-ball': PhosphorIconsDuotone.soccerBall,
  'football': PhosphorIconsDuotone.football,
  'tennis-ball': PhosphorIconsDuotone.tennisBall,
  'volleyball': PhosphorIconsDuotone.volleyball,
  'baseball': PhosphorIconsDuotone.baseball,
  'golf': PhosphorIconsDuotone.golf,
  'hockey': PhosphorIconsDuotone.hockey,
  'boxing-glove': PhosphorIconsDuotone.boxingGlove,
  'person-simple-run': PhosphorIconsDuotone.personSimpleRun,
  'person-simple-swim': PhosphorIconsDuotone.personSimpleSwim,
  'person-simple-bike': PhosphorIconsDuotone.personSimpleBike,
  'person-simple-ski': PhosphorIconsDuotone.personSimpleSki,
  'person-simple-snowboard': PhosphorIconsDuotone.personSimpleSnowboard,
  'person-simple-hike': PhosphorIconsDuotone.personSimpleHike,
  'person-simple-tai-chi': PhosphorIconsDuotone.personSimpleTaiChi,
  'swimming-pool': PhosphorIconsDuotone.swimmingPool,
  'trophy': PhosphorIconsDuotone.trophy,
  'medal': PhosphorIconsDuotone.medal,
  'sneaker': PhosphorIconsDuotone.sneaker,
  'racquet': PhosphorIconsDuotone.racquet,
  'ping-pong': PhosphorIconsDuotone.pingPong,
  'bowling-ball': PhosphorIconsDuotone.bowlingBall,
  'flag-checkered': PhosphorIconsDuotone.flagCheckered,
  'timer': PhosphorIconsDuotone.timer,
  'guitar': PhosphorIconsDuotone.guitar,
  'piano-keys': PhosphorIconsDuotone.pianoKeys,
  'microphone-stage': PhosphorIconsDuotone.microphoneStage,
  'headphones': PhosphorIconsDuotone.headphones,
  'vinyl-record': PhosphorIconsDuotone.vinylRecord,
  'broadcast': PhosphorIconsDuotone.broadcast,
  'speaker-hifi': PhosphorIconsDuotone.speakerHifi,
  'film-slate': PhosphorIconsDuotone.filmSlate,
  'film-reel': PhosphorIconsDuotone.filmReel,
  'television': PhosphorIconsDuotone.television,
  'popcorn': PhosphorIconsDuotone.popcorn,
  'mask-happy': PhosphorIconsDuotone.maskHappy,
  'game-controller': PhosphorIconsDuotone.gameController,
  'joystick': PhosphorIconsDuotone.joystick,
  'dice-five': PhosphorIconsDuotone.diceFive,
  'cards': PhosphorIconsDuotone.cards,
  'puzzle-piece': PhosphorIconsDuotone.puzzlePiece,
  'lego': PhosphorIconsDuotone.lego,
  'poker-chip': PhosphorIconsDuotone.pokerChip,
  'pencil-line': PhosphorIconsDuotone.pencilLine,
  'swatches': PhosphorIconsDuotone.swatches,
  'shapes': PhosphorIconsDuotone.shapes,
  'paint-bucket': PhosphorIconsDuotone.paintBucket,
  'yarn': PhosphorIconsDuotone.yarn,
  'scissors': PhosphorIconsDuotone.scissors,
  'needle': PhosphorIconsDuotone.needle,
  'sticker': PhosphorIconsDuotone.sticker,
  'confetti': PhosphorIconsDuotone.confetti,
  'balloon': PhosphorIconsDuotone.balloon,
  'disco-ball': PhosphorIconsDuotone.discoBall,
  'cheers': PhosphorIconsDuotone.cheers,
  'calendar-heart': PhosphorIconsDuotone.calendarHeart,
  'hand-waving': PhosphorIconsDuotone.handWaving,
  'hands-clapping': PhosphorIconsDuotone.handsClapping,
  'thumbs-up': PhosphorIconsDuotone.thumbsUp,
  'quotes': PhosphorIconsDuotone.quotes,
  'article': PhosphorIconsDuotone.article,
  'rss': PhosphorIconsDuotone.rss,
  'shopping-cart': PhosphorIconsDuotone.shoppingCart,
  'storefront': PhosphorIconsDuotone.storefront,
  'tag': PhosphorIconsDuotone.tag,
  't-shirt': PhosphorIconsDuotone.tShirt,
  'dress': PhosphorIconsDuotone.dress,
  'pants': PhosphorIconsDuotone.pants,
  'high-heel': PhosphorIconsDuotone.highHeel,
  'handbag': PhosphorIconsDuotone.handbag,
  'sunglasses': PhosphorIconsDuotone.sunglasses,
  'watch': PhosphorIconsDuotone.watch,
  'crown': PhosphorIconsDuotone.crown,
  'package': PhosphorIconsDuotone.package,
  'tree-evergreen': PhosphorIconsDuotone.treeEvergreen,
  'flower': PhosphorIconsDuotone.flower,
  'flower-lotus': PhosphorIconsDuotone.flowerLotus,
  'flower-tulip': PhosphorIconsDuotone.flowerTulip,
  'cactus': PhosphorIconsDuotone.cactus,
  'acorn': PhosphorIconsDuotone.acorn,
  'clover': PhosphorIconsDuotone.clover,
  'butterfly': PhosphorIconsDuotone.butterfly,
  'bug-beetle': PhosphorIconsDuotone.bugBeetle,
  'farm': PhosphorIconsDuotone.farm,
  'barn': PhosphorIconsDuotone.barn,
  'sun': PhosphorIconsDuotone.sun,
  'moon': PhosphorIconsDuotone.moon,
  'moon-stars': PhosphorIconsDuotone.moonStars,
  'cloud-rain': PhosphorIconsDuotone.cloudRain,
  'cloud-snow': PhosphorIconsDuotone.cloudSnow,
  'cloud-lightning': PhosphorIconsDuotone.cloudLightning,
  'snowflake': PhosphorIconsDuotone.snowflake,
  'wind': PhosphorIconsDuotone.wind,
  'rainbow': PhosphorIconsDuotone.rainbow,
  'waves': PhosphorIconsDuotone.waves,
  'fire': PhosphorIconsDuotone.fire,
  'tornado': PhosphorIconsDuotone.tornado,
  'shooting-star': PhosphorIconsDuotone.shootingStar,
  'recycle': PhosphorIconsDuotone.recycle,
  'yin-yang': PhosphorIconsDuotone.yinYang,
  'hands-praying': PhosphorIconsDuotone.handsPraying,
  'infinity': PhosphorIconsDuotone.infinity,
  'peace': PhosphorIconsDuotone.peace,
  'spiral': PhosphorIconsDuotone.spiral,
  'eye': PhosphorIconsDuotone.eye,
  'detective': PhosphorIconsDuotone.detective,
  'ghost': PhosphorIconsDuotone.ghost,
  'alien': PhosphorIconsDuotone.alien,
  'flying-saucer': PhosphorIconsDuotone.flyingSaucer,
  'hourglass': PhosphorIconsDuotone.hourglass,
  'clock': PhosphorIconsDuotone.clock,
  'alarm': PhosphorIconsDuotone.alarm,
};

/// Names available to the LLM picker. Stable iteration order so the prompt
/// is deterministic.
List<String> phosphorIconNames() => _phosphorDuotoneRegistry.keys.toList();

/// Resolve a kebab-case Phosphor icon name to its IconData. Returns null
/// when the name is not in the curated registry.
PhosphorDuotoneIconData? phosphorIconByName(String? name) {
  if (name == null) return null;
  final key = name.trim().toLowerCase();
  return _phosphorDuotoneRegistry[key] ?? _classifierDuotoneRegistry[key];
}

/// Regular-weight Phosphor icons for the folder picker. Visual consistency
/// with the chat list category icons ("All Chats", "Favorites") which also
/// use the regular weight. Subset of the duotone registry — only icons that
/// make sense as folder labels.
const Map<String, IconData> _phosphorRegularFolderRegistry = {
  'folder': PhosphorIconsRegular.folder,
  'folder-open': PhosphorIconsRegular.folderOpen,
  'briefcase': PhosphorIconsRegular.briefcase,
  'building': PhosphorIconsRegular.building,
  'house': PhosphorIconsRegular.house,
  'heart': PhosphorIconsRegular.heart,
  'star': PhosphorIconsRegular.star,
  'book-open': PhosphorIconsRegular.bookOpen,
  'books': PhosphorIconsRegular.books,
  'note': PhosphorIconsRegular.note,
  'notebook': PhosphorIconsRegular.notebook,
  'pencil-simple': PhosphorIconsRegular.pencilSimple,
  'file-text': PhosphorIconsRegular.fileText,
  'paint-brush': PhosphorIconsRegular.paintBrush,
  'palette': PhosphorIconsRegular.palette,
  'sparkle': PhosphorIconsRegular.sparkle,
  'lightbulb': PhosphorIconsRegular.lightbulb,
  'magic-wand': PhosphorIconsRegular.magicWand,
  'magnifying-glass': PhosphorIconsRegular.magnifyingGlass,
  'flask': PhosphorIconsRegular.flask,
  'microscope': PhosphorIconsRegular.microscope,
  'chart-line-up': PhosphorIconsRegular.chartLineUp,
  'chart-bar': PhosphorIconsRegular.chartBar,
  'currency-dollar': PhosphorIconsRegular.currencyDollar,
  'wallet': PhosphorIconsRegular.wallet,
  'credit-card': PhosphorIconsRegular.creditCard,
  'code': PhosphorIconsRegular.code,
  'terminal-window': PhosphorIconsRegular.terminalWindow,
  'gear': PhosphorIconsRegular.gear,
  'cpu': PhosphorIconsRegular.cpu,
  'lock': PhosphorIconsRegular.lock,
  'shield-check': PhosphorIconsRegular.shieldCheck,
  'key': PhosphorIconsRegular.key,
  'calendar': PhosphorIconsRegular.calendar,
  'list-checks': PhosphorIconsRegular.listChecks,
  'clipboard-text': PhosphorIconsRegular.clipboardText,
  'heartbeat': PhosphorIconsRegular.heartbeat,
  'pill': PhosphorIconsRegular.pill,
  'fork-knife': PhosphorIconsRegular.forkKnife,
  'coffee': PhosphorIconsRegular.coffee,
  'airplane-tilt': PhosphorIconsRegular.airplaneTilt,
  'map-pin': PhosphorIconsRegular.mapPin,
  'suitcase': PhosphorIconsRegular.suitcase,
  'image': PhosphorIconsRegular.image,
  'camera': PhosphorIconsRegular.camera,
  'music-note': PhosphorIconsRegular.musicNote,
  'rocket': PhosphorIconsRegular.rocket,
  'lightning': PhosphorIconsRegular.lightning,
  'cloud': PhosphorIconsRegular.cloud,
  'globe': PhosphorIconsRegular.globe,
  'gift': PhosphorIconsRegular.gift,
  'robot': PhosphorIconsRegular.robot,
};

/// Names shown in the folder icon picker, in display order.
List<String> folderPickerIconNames() =>
    _phosphorRegularFolderRegistry.keys.toList();

/// Resolve a folder's stored icon string to a Phosphor regular IconData.
/// Returns null for legacy emoji values or unrecognised names.
IconData? folderIconByName(String? name) {
  if (name == null) return null;
  return _phosphorRegularFolderRegistry[name.trim().toLowerCase()];
}

/// Render a folder's stored icon — Phosphor regular icon when the value is
/// a recognised key, otherwise the legacy emoji as text. Falls back to the
/// default folder glyph when the value is null/empty.
Widget folderIconWidget(
  String? raw, {
  required double size,
  required Color color,
}) {
  final phosphor = folderIconByName(raw);
  if (phosphor != null) {
    return Icon(phosphor, size: size, color: color);
  }
  if (raw != null && raw.trim().isNotEmpty) {
    // Legacy emoji — render as text.
    return Text(raw, style: TextStyle(fontSize: size * 0.95));
  }
  return Icon(PhosphorIconsRegular.folder, size: size, color: color);
}

const Map<String, String> _systemPromptBuiltInIconNames = {
  'assistant': 'robot',
  'coder': 'code',
  'writer': 'pencil-simple',
  'translator': 'globe',
  'roleplay': 'magic-wand',
  'tutor': 'books',
  'analyst': 'chart-bar',
  'brainstorm': 'lightbulb',
  'summarizer': 'file-text',
  'tracker': 'clipboard-text',
  'concise': 'lightning',
  'researcher': 'microscope',
  'coach': 'rocket',
  'professional': 'briefcase',
};

const Map<String, String> _systemPromptIconAliases = {
  'chats': 'robot',
  'chats-circle': 'robot',
  'invoice': 'file-text',
  'receipt': 'file-text',
  'person': 'heart',
  'users': 'heart',
  'handshake': 'heart',
  'smiley-wink': 'heart',
  'newspaper': 'file-text',
  'pen-nib': 'pencil-simple',
  'test-tube': 'flask',
  'tree': 'globe',
  'plant': 'globe',
  'leaf': 'globe',
  'database': 'chart-bar',
  'bank': 'currency-dollar',
  'wrench': 'gear',
  'stethoscope': 'heartbeat',
  'compass': 'map-pin',
  'video': 'image',
  'microphone': 'music-note',
  'horse': 'rocket',
  'cheese': 'coffee',
  'shopping-bag': 'gift',
};

/// Names shown in the system prompt icon picker, in display order.
List<String> systemPromptPickerIconNames() {
  final names = folderPickerIconNames();
  return [
    'robot',
    for (final name in names)
      if (name != 'robot') name,
  ];
}

/// Resolve a system prompt's stored icon string to the shared Phosphor regular
/// icon key used by folders. Legacy emoji values are mapped where possible and
/// otherwise fall back to `robot` so prompt UI stays stylistically consistent.
String systemPromptIconName(String? raw, {String? builtInKey}) {
  final value = raw?.trim();
  final direct = _folderIconNameOrAlias(value);
  if (direct != null) return direct;

  final builtIn = _folderIconNameOrAlias(
    _systemPromptBuiltInIconNames[builtInKey?.trim().toLowerCase()],
  );
  if (builtIn != null) return builtIn;

  if (value != null && value.startsWith('phosphor:')) {
    final spec = value.substring('phosphor:'.length);
    final atIdx = spec.indexOf('@');
    final iconName = atIdx >= 0 ? spec.substring(0, atIdx) : spec;
    final parsed = _folderIconNameOrAlias(iconName);
    if (parsed != null) return parsed;
  }

  final mapped = _emojiMap[value]?.icon;
  final mappedIcon = _folderIconNameOrAlias(mapped);
  if (mappedIcon != null) return mappedIcon;

  return 'robot';
}

Widget systemPromptIconWidget(
  String? raw, {
  String? builtInKey,
  required double size,
  required Color color,
}) {
  final iconName = systemPromptIconName(raw, builtInKey: builtInKey);
  final icon = folderIconByName(iconName) ?? PhosphorIconsRegular.robot;
  return Icon(icon, size: size, color: color);
}

String? _folderIconNameOrAlias(String? raw) {
  if (raw == null) return null;
  final name = raw.trim().toLowerCase();
  if (name.isEmpty) return null;
  if (folderIconByName(name) != null) return name;
  final alias = _systemPromptIconAliases[name];
  if (alias != null && folderIconByName(alias) != null) return alias;
  return null;
}

/// Mapping from common emojis to a (icon, hue) pair, used as a runtime
/// migration path: existing conversations with user-set emojis render via
/// the Phosphor system. Unmapped emojis fall through to the emoji-as-glyph
/// path so nothing renders as a question mark.
const Map<String, ({String icon, HueToken hue})> _emojiMap = {
  // Work / business
  '💼': (icon: 'briefcase', hue: HueToken.amber),
  '🏢': (icon: 'building', hue: HueToken.navy),
  '💰': (icon: 'currency-dollar', hue: HueToken.green),
  '💳': (icon: 'credit-card', hue: HueToken.navy),
  '🧾': (icon: 'receipt', hue: HueToken.navy),
  // Personal
  '🏠': (icon: 'house', hue: HueToken.rose),
  '❤️': (icon: 'heart', hue: HueToken.rose),
  '❤': (icon: 'heart', hue: HueToken.rose),
  '👋': (icon: 'handshake', hue: HueToken.navy),
  '🤝': (icon: 'handshake', hue: HueToken.navy),
  '😀': (icon: 'smiley-wink', hue: HueToken.amber),
  '🙂': (icon: 'smiley-wink', hue: HueToken.amber),
  // Health
  '💊': (icon: 'pill', hue: HueToken.rose),
  '🏥': (icon: 'stethoscope', hue: HueToken.rose),
  // Reading / writing
  '📖': (icon: 'book-open', hue: HueToken.amber),
  '📚': (icon: 'books', hue: HueToken.amber),
  '📰': (icon: 'newspaper', hue: HueToken.amber),
  '📝': (icon: 'note', hue: HueToken.rose),
  '📓': (icon: 'notebook', hue: HueToken.rose),
  '✏️': (icon: 'pencil-simple', hue: HueToken.rose),
  '✒️': (icon: 'pen-nib', hue: HueToken.rose),
  // Creative
  '🎨': (icon: 'paint-brush', hue: HueToken.violet),
  '✨': (icon: 'sparkle', hue: HueToken.violet),
  '💡': (icon: 'lightbulb', hue: HueToken.violet),
  // Research
  '🔍': (icon: 'magnifying-glass', hue: HueToken.green),
  '🔎': (icon: 'magnifying-glass', hue: HueToken.green),
  '🧪': (icon: 'flask', hue: HueToken.green),
  '🔬': (icon: 'microscope', hue: HueToken.green),
  // Growth
  '📈': (icon: 'chart-line-up', hue: HueToken.green),
  '📊': (icon: 'chart-bar', hue: HueToken.teal),
  '🌳': (icon: 'tree', hue: HueToken.green),
  '🌱': (icon: 'plant', hue: HueToken.green),
  // Code / tech
  '💻': (icon: 'code', hue: HueToken.cyan),
  '🖥️': (icon: 'terminal-window', hue: HueToken.cyan),
  '🤖': (icon: 'robot', hue: HueToken.cyan),
  '⚙️': (icon: 'gear', hue: HueToken.navy),
  '🔧': (icon: 'wrench', hue: HueToken.navy),
  '🛠️': (icon: 'wrench', hue: HueToken.navy),
  // Privacy
  '🔒': (icon: 'lock', hue: HueToken.navy),
  '🔐': (icon: 'lock', hue: HueToken.navy),
  '🛡️': (icon: 'shield-check', hue: HueToken.navy),
  '🔑': (icon: 'key', hue: HueToken.navy),
  // Calendar
  '📅': (icon: 'calendar', hue: HueToken.navy),
  '📆': (icon: 'calendar', hue: HueToken.navy),
  '📋': (icon: 'clipboard-text', hue: HueToken.navy),
  '✅': (icon: 'list-checks', hue: HueToken.green),
  // Food / drink
  '🍴': (icon: 'fork-knife', hue: HueToken.amber),
  '🍔': (icon: 'fork-knife', hue: HueToken.amber),
  '🍕': (icon: 'fork-knife', hue: HueToken.amber),
  '☕': (icon: 'coffee', hue: HueToken.amber),
  '🧀': (icon: 'cheese', hue: HueToken.amber),
  // Travel
  '✈️': (icon: 'airplane-tilt', hue: HueToken.amber),
  '📍': (icon: 'map-pin', hue: HueToken.amber),
  '🧳': (icon: 'suitcase', hue: HueToken.amber),
  '🧭': (icon: 'compass', hue: HueToken.amber),
  // Misc
  '🚀': (icon: 'rocket', hue: HueToken.violet),
  '⚡': (icon: 'lightning', hue: HueToken.amber),
  '🐎': (icon: 'horse', hue: HueToken.amber),
  '🌥️': (icon: 'cloud', hue: HueToken.cyan),
  '☁️': (icon: 'cloud', hue: HueToken.cyan),
  '🌍': (icon: 'globe', hue: HueToken.teal),
  '🎁': (icon: 'gift', hue: HueToken.rose),
  '🛍️': (icon: 'shopping-bag', hue: HueToken.amber),
  '⭐': (icon: 'star', hue: HueToken.amber),
  '🌟': (icon: 'star', hue: HueToken.amber),
};

/// Resolved render spec for a conversation tile. Either an IconData (from
/// the Phosphor registry) or a literal emoji string to render in-place.
class ConversationIconSpec {
  const ConversationIconSpec({this.icon, this.emoji, required this.hue});

  final PhosphorDuotoneIconData? icon;
  final String? emoji;
  final HueToken hue;

  /// Parse the conversation's `emoji` column. Recognised formats:
  /// - `phosphor:<icon-name>@<hue>` → looks up the registry
  /// - `<emoji>` → maps via `_emojiMap`; falls through to literal render
  /// - empty / null → default chats + navy
  factory ConversationIconSpec.fromRaw(String? raw) {
    raw = ConversationIconChoice.displayIcon(raw);
    if (raw == null || raw.trim().isEmpty) {
      return const ConversationIconSpec(
        icon: PhosphorIconsDuotone.chats,
        hue: HueToken.navy,
      );
    }
    final value = raw.trim();
    if (value.startsWith('phosphor:')) {
      final spec = value.substring('phosphor:'.length);
      final atIdx = spec.indexOf('@');
      final iconName = atIdx >= 0 ? spec.substring(0, atIdx) : spec;
      final hueName = atIdx >= 0 ? spec.substring(atIdx + 1) : 'navy';
      final iconData =
          phosphorIconByName(iconName) ?? PhosphorIconsDuotone.chats;
      return ConversationIconSpec(icon: iconData, hue: HueToken.parse(hueName));
    }
    final mapped = _emojiMap[value];
    if (mapped != null) {
      final iconData =
          phosphorIconByName(mapped.icon) ?? PhosphorIconsDuotone.chats;
      return ConversationIconSpec(icon: iconData, hue: mapped.hue);
    }
    // Unknown emoji: keep rendering it as text on the navy tile so the
    // user's original choice isn't lost.
    return ConversationIconSpec(emoji: value, hue: HueToken.navy);
  }

  /// Encode an icon + hue for storage in the conversation's `emoji` column.
  static String encode(String iconName, HueToken hue) {
    return 'phosphor:${iconName.trim().toLowerCase()}@${hue.name}';
  }
}

/// 40×40 tinted tile rendering the Phosphor duotone glyph for a conversation.
class ConversationIconTile extends StatelessWidget {
  const ConversationIconTile({super.key, required this.raw, this.size = 40});

  /// Raw value from `Conversation.emoji` (now also storing
  /// `phosphor:<icon>@<hue>`).
  final String? raw;
  final double size;

  @override
  Widget build(BuildContext context) {
    final spec = ConversationIconSpec.fromRaw(raw);
    final colors = hueColorsFor(spec.hue);
    final iconSize = size * 0.55;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: colors.background,
        borderRadius: BorderRadius.circular(
          size <= 36 ? AppRadius.tileSm : AppRadius.tile,
        ),
        border: Border.all(color: colors.border, width: 1),
      ),
      alignment: Alignment.center,
      child: spec.icon != null
          ? PhosphorIcon(
              spec.icon!,
              size: iconSize,
              color: colors.foreground,
              duotoneSecondaryOpacity: 0.35,
              duotoneSecondaryColor: colors.foreground,
            )
          : Text(spec.emoji ?? '?', style: TextStyle(fontSize: iconSize)),
    );
  }
}
