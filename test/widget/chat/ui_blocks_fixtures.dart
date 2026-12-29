// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

// Representative content, shared by layout checks and reviewed goldens.
const uiBlockSources = <String, String>{
  'chart':
      '{"type":"chart","title":"Visits","kind":"bar","labels":["Mon","Tue","Wed"],"series":[{"name":"This week","values":[1200,1800,1500]},{"name":"Last week","values":[900,1400,1100]}]}',
  'table':
      '{"type":"table","title":"Options","columns":[{"label":"Name"},{"label":"Cost"}],"rows":[["Local",30],["Cloud",20],["Hybrid",25]]}',
  'compare':
      '{"type":"compare","title":"Two routes","items":[{"name":"Train","badge":"Suggested","pros":["City centre"],"cons":["Fixed times"]},{"name":"Car","subtitle":"Flexible departure","pros":["Door to door"],"cons":["Parking"]}]}',
  'steps':
      '{"type":"steps","title":"Get ready","checkable":true,"items":[{"title":"Choose a route","detail":"Compare the travel times."},{"title":"Book a seat","meta":"Before Friday"}]}',
  'stats':
      '{"type":"stats","title":"Trip estimate","items":[{"label":"Time","value":"2 h","note":"Each way"},{"label":"Cost","value":"€30"},{"label":"Changes","value":"0"},{"label":"Distance","value":"120 km"}]}',
  'choices':
      '{"type":"choices","title":"Next step","prompt":"Which route fits?","options":[{"label":"Train","reply":"Show train options"},{"label":"Car"}]}',
  'form':
      '{"type":"form","title":"Travel plan","fields":[{"id":"name","label":"Name","kind":"text","required":true},{"id":"people","label":"People","kind":"number","min":1,"max":8,"required":true},{"id":"route","label":"Route","kind":"select","options":["Train","Car"]},{"id":"days","label":"Days","kind":"slider","min":1,"max":10,"step":1},{"id":"return","label":"Return trip","kind":"toggle"}]}',
  'calc':
      '{"type":"calc","title":"Fare estimate","inputs":[{"id":"people","label":"People","min":1,"max":8,"step":1,"default":2}],"outputs":[{"label":"Total","formula":"people*30","unit":"€"}]}',
};
UiBlock fixtureBlock(String type) => parseUiBlock(uiBlockSources[type]!);
String get uiFixtureMessage =>
    uiBlockSources.values.map((source) => '```ui\n$source\n```').join('\n\n');
