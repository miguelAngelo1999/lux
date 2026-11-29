import 'package:flutter/material.dart';
import 'package:lux/const/const.dart';
import 'package:lux/model/app.dart';
import 'package:lux/theme.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/widget/lux_icons.dart';
import 'package:provider/provider.dart';

class ProxyItemActionMenu extends StatefulWidget {
  final void Function(ProxyItemAction action) onClick;
  final MenuController controller;
  final String id;
  final String type;
  final bool passwordLocked;
  final bool hasPac;

  const ProxyItemActionMenu(
      {super.key,
      required this.controller,
      required this.onClick,
      required this.id,
      required this.type,
      this.passwordLocked = false,
      this.hasPac = false});

  @override
  State<ProxyItemActionMenu> createState() => _ProxyItemActionMenuState();
}

class _ProxyItemActionMenuState extends State<ProxyItemActionMenu> {
  FocusNode buttonFocusNode = FocusNode(debugLabel: 'Menu Button');

  @override
  void dispose() {
    buttonFocusNode.dispose();
    super.dispose();
  }

  Widget _buildItem({
    required LuxTokens tokens,
    required IconData icon,
    required String label,
    VoidCallback? onPressed,
    bool isDanger = false,
  }) {
    final disabled = onPressed == null;
    final fg = disabled
        ? tokens.textMuted
        : (isDanger ? tokens.danger : tokens.textPrimary);
    final iconColor = disabled
        ? tokens.textMuted
        : (isDanger ? tokens.danger : tokens.textSecondary);

    return MenuItemButton(
      onPressed: onPressed,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: iconColor),
          const SizedBox(width: 9),
          Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w400,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = LuxTokens.of(context);
    return Consumer<AppStateModel>(builder: (context, appState, child) {
      final isDeleteDisabled =
          appState.isStarted && appState.selectedProxyId == widget.id;

      final actionItems = <Widget>[
        _buildItem(
          tokens: tokens,
          icon: Icons.edit_outlined,
          label: tr().edit,
          onPressed: () => widget.onClick(ProxyItemAction.edit),
        ),
        if (widget.type == 'ss')
          _buildItem(
            tokens: tokens,
            icon: Icons.qr_code,
            label: tr().qrCode,
            onPressed: () => widget.onClick(ProxyItemAction.qrCode),
          ),
        _buildItem(
          tokens: tokens,
          icon: Icons.copy_outlined,
          label: tl(context, 'Duplicate'),
          onPressed: () => widget.onClick(ProxyItemAction.duplicate),
        ),
        if (widget.hasPac)
          _buildItem(
            tokens: tokens,
            icon: Icons.alt_route,
            label: tl(context, 'Active PAC Rules'),
            onPressed: () => widget.onClick(ProxyItemAction.viewPacRules),
          ),
        if (!widget.passwordLocked) ...[
          _buildItem(
            tokens: tokens,
            icon: Icons.visibility_outlined,
            label: tr().peekPassword,
            onPressed: () => widget.onClick(ProxyItemAction.peekPassword),
          ),
          _buildItem(
            tokens: tokens,
            icon: Icons.lock_outline,
            label: tr().lockPassword,
            onPressed: () => widget.onClick(ProxyItemAction.lockPassword),
          ),
        ] else
          _buildItem(
            tokens: tokens,
            icon: Icons.lock,
            label: tr().passwordLockedLabel,
            onPressed: null,
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          child: Divider(height: 1, thickness: 1, color: tokens.hairline),
        ),
        _buildItem(
          tokens: tokens,
          icon: Icons.delete_outline,
          label: tr().delete,
          isDanger: true,
          onPressed: isDeleteDisabled
              ? null
              : () => widget.onClick(ProxyItemAction.delete),
        ),
      ];

      return MenuAnchor(
        childFocusNode: buttonFocusNode,
        controller: widget.controller,
        menuChildren: actionItems,
        builder: (_, MenuController controller, Widget? child) {
          return InkWell(
            focusNode: buttonFocusNode,
            borderRadius: BorderRadius.circular(6),
            onTap: () {
              if (controller.isOpen) {
                controller.close();
              } else {
                controller.open();
              }
            },
            child: SizedBox(
              width: 28,
              height: 28,
              child: Center(
                child: LuxIcon(
                  LuxGlyph.moreHorizontal,
                  size: 15,
                  color: tokens.textMuted,
                ),
              ),
            ),
          );
        },
      );
    });
  }
}
