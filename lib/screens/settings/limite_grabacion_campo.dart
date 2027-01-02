import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/theme/app_theme.dart';

/// Tiempo máximo opcional de la grabadora de pruebas, en minutos. Vacío = sin límite.
class LimiteGrabacionCampo extends StatelessWidget {
  final TextEditingController controller;
  const LimiteGrabacionCampo({super.key, required this.controller});

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
        onTapOutside: (_) => FocusScope.of(context).unfocus(),
        style: GoogleFonts.inter(fontSize: 14, color: AppColors.textPrimary),
        decoration: InputDecoration(
          labelText: 'Tiempo máximo en minutos (opcional)',
          helperText: 'Vacío: sin límite',
          labelStyle: GoogleFonts.inter(fontSize: 13, color: AppColors.textSecondary),
          helperStyle: GoogleFonts.inter(fontSize: 11, color: AppColors.textSecondary),
        ),
      );
}
