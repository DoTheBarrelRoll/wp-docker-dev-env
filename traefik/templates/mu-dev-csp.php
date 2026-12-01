<?php
/**
 * Plugin Name: Local uploads fallback CSP
 * Description: Allows images and media from the production site in the Content Security Policy, so uploads that nginx redirects to production are not blocked.
 */

add_filter(
	'wp_headers',
	function ( $headers ) {
		// nginx redirects a missing upload to production, and the browser
		// checks the redirect target against the CSP. A theme that sends its
		// policy through wp_headers has added it by now; this runs last and
		// adds the production origin to the directives that govern uploads.
		$origin = 'https://${PROD_URL}';

		foreach ( $headers as $name => $value ) {
			if ( 0 !== strcasecmp( $name, 'Content-Security-Policy' ) || ! is_string( $value ) ) {
				continue;
			}

			$directives = array();
			foreach ( explode( ';', $value ) as $directive ) {
				$tokens = preg_split( '/\s+/', trim( $directive ), -1, PREG_SPLIT_NO_EMPTY );
				if ( $tokens ) {
					$directives[ strtolower( array_shift( $tokens ) ) ] = $tokens;
				}
			}

			foreach ( array( 'img-src', 'media-src' ) as $key ) {
				if ( ! isset( $directives[ $key ] ) ) {
					// Without its own directive, the type falls back to
					// default-src, and with neither it is unrestricted.
					if ( ! isset( $directives['default-src'] ) ) {
						continue;
					}
					$directives[ $key ] = $directives['default-src'];
				}

				$sources = array_diff( $directives[ $key ], array( "'none'" ) );
				if ( ! in_array( $origin, $sources, true ) ) {
					$sources[] = $origin;
				}
				$directives[ $key ] = array_values( $sources );
			}

			$parts = array();
			foreach ( $directives as $key => $sources ) {
				$parts[] = trim( $key . ' ' . implode( ' ', $sources ) );
			}
			$headers[ $name ] = implode( '; ', $parts );
		}

		return $headers;
	},
	PHP_INT_MAX
);
