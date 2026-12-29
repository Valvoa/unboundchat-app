// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';

class TestAddCodeActions implements AddCodeActions {
  @override
  AddCodeView view = const AddCodeView(AddCodePhase.entering);
  @override
  void Function() onChanged = () {};
  Completer<void>? waiting;
  int starts = 0, rejections = 0, matches = 0, closes = 0;
  String? submitted;
  @override
  Future<void> start() async {
    starts++;
  }

  @override
  Future<void> submit(String input) async {
    submitted = input;
  }

  @override
  Future<void> presented() async {}
  @override
  Future<void> match() async {
    matches++;
    await waiting?.future;
  }

  @override
  Future<void> reject({required bool mismatch}) async {
    rejections++;
  }

  @override
  Future<void> check() async {}
  @override
  Future<void> newCode() async {}
  @override
  Future<void> close() async {
    closes++;
  }
}
