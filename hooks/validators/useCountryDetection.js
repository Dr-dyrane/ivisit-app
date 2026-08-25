import { useState, useEffect } from "react";
import * as Location from "expo-location";
import countries from "../../data/countries";
import { useOptionalLocation } from "../../contexts/GlobalLocationContext";

/**
 * useCountryDetection Hook
 *
 * Detects user's country via location with fallback
 * Now uses GlobalLocationContext for instant cached location
 * Separates location logic from UI
 *
 * @returns {Object} - Country detection state
 */
export default function useCountryDetection() {
	const fallbackCountry = countries.find((c) => c.code === "US") || countries[0];
	const [country, setCountry] = useState(fallbackCountry);
	const [loading, setLoading] = useState(false);
	const [error, setError] = useState(null);
	
	// Use cached location from GlobalLocationContext
	const { location, hasPermission } = useOptionalLocation();

	useEffect(() => {
		let active = true;

		const detectCountry = async () => {
			if (!location || !hasPermission) return;

			setLoading(true);
			setError(null);
			try {
				const geocode = await Location.reverseGeocodeAsync({
					latitude: location.latitude,
					longitude: location.longitude,
				});
				const isoCountryCode = geocode[0]?.isoCountryCode?.toUpperCase();
				const found = countries.find((item) => item.code === isoCountryCode);
				if (active && found) setCountry(found);
			} catch (err) {
				if (active) setError(err);
			} finally {
				if (active) setLoading(false);
			}
		};

		detectCountry();
		return () => {
			active = false;
		};
	}, [location, hasPermission]);

	return { country, setCountry, loading, error };
}
