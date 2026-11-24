import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

Future<String?> pickLocalFolder() => Platform.isAndroid
    ? const MethodChannel('org.slion.eh2pdf/local_images')
          .invokeMethod<String>('pick')
    : FilePicker.getDirectoryPath();
