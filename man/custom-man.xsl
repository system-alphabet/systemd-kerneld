<?xml version='1.0'?>

<!--
  Man page title-line override for systemd-kerneld.

  The page body and section formatting come from the DocBook manpages
  stylesheet. Only the .TH line is replaced so that the manual name and
  version match the rest of the project.
-->

<xsl:stylesheet xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
                version="1.0">

<xsl:import href="http://docbook.sourceforge.net/release/xsl/current/manpages/docbook.xsl"/>

<xsl:param name="kerneld.version" select="'0.1.0'"/>

<xsl:template name="TH.title.line">
    <xsl:param name="title"/>
    <xsl:param name="section"/>
    <xsl:param name="extra1"/>
    <xsl:param name="extra2"/>
    <xsl:param name="extra3"/>

    <xsl:text>.TH "</xsl:text>
    <xsl:value-of select="translate(normalize-space($title),
                                    'abcdefghijklmnopqrstuvwxyz',
                                    'ABCDEFGHIJKLMNOPQRSTUVWXYZ')"/>
    <xsl:text>" "</xsl:text>
    <xsl:value-of select="normalize-space($section)"/>
    <xsl:text>" "" "systemd-kerneld </xsl:text>
    <xsl:value-of select="$kerneld.version"/>
    <xsl:text>" "</xsl:text>
    <xsl:value-of select="normalize-space($extra3)"/>
    <xsl:text>"&#10;</xsl:text>
</xsl:template>

</xsl:stylesheet>
